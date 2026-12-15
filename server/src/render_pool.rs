//! pdfium render pool (process-local worker threads).
//!
//! pdfium is process-global, not `Send`, and not safe for concurrent calls, so
//! v1 uses exactly one dedicated render thread that both initializes and uses
//! the library. Jobs are queued over a channel; a process-isolated pool (one
//! child process per worker) is the documented upgrade path. The pool holds
//! only `Send` handles, which keeps the Axum state `Send + Sync`.

use image::imageops::FilterType;
use image::{ExtendedColorType, ImageEncoder, RgbaImage};
use moka::sync::Cache;
use pdfium_render::prelude::*;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub const TILE_PX: u32 = 512;
pub const MAX_RENDER_DIMENSION: u32 = 4096;
/// Hard cap on one rendered page image. A 503 MB PDF can otherwise ask for a
/// 16 MP RGBA buffer that, combined with pdfium's bitmap, pushes a debug server
/// into an allocation failure. 8 MP is still enough for readable crops.
pub const MAX_RENDER_PIXELS: f32 = 8_000_000.0;
const JOB_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug, thiserror::Error)]
pub enum RenderError {
    #[error("pdfium is not available: {0}")]
    Unavailable(String),
    #[error("pdfium error: {0}")]
    Pdfium(#[from] PdfiumError),
    #[error("page {0} not found")]
    PageNotFound(u32),
    #[error("invalid clip rectangle")]
    InvalidRect,
    #[error("image encoding failed: {0}")]
    Image(String),
    #[error("render worker timed out")]
    Timeout,
    #[error("render worker returned the wrong reply")]
    InternalMismatch,
}

enum Reply {
    Tile(Result<Vec<u8>, RenderError>),
    Crop(Result<RgbaImage, RenderError>),
}

enum Job {
    Tile {
        path: PathBuf,
        page: u32,
        epoch: u32,
        display_width_pt: f32,
        display_height_pt: f32,
        scale: f32,
        tile_x: u32,
        tile_y: u32,
        reply: Sender<Reply>,
    },
    Crop {
        path: PathBuf,
        page: u32,
        epoch: u32,
        ink_rev: u64,
        display_width_pt: f32,
        display_height_pt: f32,
        display_rect: [f32; 4],
        scale: f32,
        transparent: bool,
        annotations: bool,
        reply: Sender<Reply>,
    },
}

/// A full-page render, keyed by the document revisions that produced it.
///
/// Every tile of a page used to reload the PDF and render the whole page
/// before cropping. Serving successive tiles from this LRU removes that
/// repeated work, which is the dominant cost of panning at high zoom.
///
/// Tiles exclude annotations, so they are keyed by the external-change epoch
/// only: our own incremental annotation appends must not invalidate them.
/// Crops include annotations and are additionally keyed by `ink_rev`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct PageImageKey {
    path: PathBuf,
    page: u32,
    render_w: u32,
    render_h: u32,
    annotations: bool,
    transparent: bool,
    epoch: u32,
    ink_rev: u64,
}

type PageCache = Cache<PageImageKey, Arc<RgbaImage>>;

/// One parsed PDF kept on the render thread. Page thumbnails for a large PDF
/// would otherwise reload and reparse the whole file for every page.
struct DocEntry {
    path: PathBuf,
    epoch: u32,
    ink_rev: u64,
    document: PdfDocument<'static>,
}

/// Tile renders exclude annotations and key on epoch only; crop renders include
/// annotations and key on epoch + ink_rev. Keep one slot each so alternating
/// tile/crop requests on a large PDF do not evict and reparse the same file.
#[derive(Default)]
struct DocCache {
    tiles: Option<DocEntry>,
    annotations: Option<DocEntry>,
}

pub struct RenderPool {
    senders: Vec<Sender<Job>>,
    low_senders: Vec<Sender<Job>>,
    next: AtomicUsize,
    availability: Result<(), String>,
}

impl RenderPool {
    pub fn new(_threads: usize, library_dir: Option<&Path>, cache_bytes: u64) -> Self {
        // `render_threads` is accepted for forward compatibility; pdfium is a
        // process-global, non-Send library, so all rendering is serialized on
        // one thread in this build.
        let mut senders = Vec::new();
        let mut low_senders = Vec::new();
        let (job_tx, job_rx) = mpsc::channel::<Job>();
        let (low_tx, low_rx) = mpsc::channel::<Job>();
        let (ready_tx, ready_rx) = mpsc::channel::<Result<(), String>>();
        let dir = library_dir.map(Path::to_path_buf);
        match std::thread::Builder::new()
            .name("inklayer-render".to_string())
            .spawn(move || match bind_pdfium(dir.as_deref()) {
                Ok(pdfium) => {
                    let _ = ready_tx.send(Ok(()));
                    worker_loop(pdfium, job_rx, low_rx, cache_bytes);
                }
                Err(error) => {
                    let _ = ready_tx.send(Err(error));
                }
            }) {
            Ok(_handle) => {}
            Err(error) => {
                return Self {
                    senders: Vec::new(),
                    low_senders: Vec::new(),
                    next: AtomicUsize::new(0),
                    availability: Err(error.to_string()),
                };
            }
        }
        let availability = match ready_rx.recv_timeout(Duration::from_secs(8)) {
            Ok(Ok(())) => {
                senders.push(job_tx);
                tracing::info!("pdfium render pool ready (single worker)");
                Ok(())
            }
            Ok(Err(error)) => Err(error),
            Err(_) => Err("timed out initializing pdfium".to_string()),
        };
        if availability.is_ok() {
            low_senders.push(low_tx);
        }
        if let Err(error) = &availability {
            tracing::warn!(%error, "pdfium unavailable; tile and crop endpoints will return 503");
        }
        Self {
            senders,
            low_senders,
            next: AtomicUsize::new(0),
            availability,
        }
    }

    pub fn is_available(&self) -> bool {
        self.availability.is_ok() && !self.senders.is_empty()
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_tile(
        &self,
        path: &Path,
        page: u32,
        epoch: u32,
        display_width_pt: f32,
        display_height_pt: f32,
        scale: f32,
        tile_x: u32,
        tile_y: u32,
    ) -> Result<Vec<u8>, RenderError> {
        let (reply_tx, reply_rx) = mpsc::channel();
        let job = Job::Tile {
            path: path.to_path_buf(),
            page,
            epoch,
            display_width_pt,
            display_height_pt,
            scale,
            tile_x,
            tile_y,
            reply: reply_tx,
        };
        self.send_job(job, false)?;
        match reply_rx.recv_timeout(JOB_TIMEOUT) {
            Ok(Reply::Tile(result)) => result,
            Ok(Reply::Crop(_)) => Err(RenderError::InternalMismatch),
            Err(RecvTimeoutError::Timeout) => Err(RenderError::Timeout),
            Err(RecvTimeoutError::Disconnected) => Err(RenderError::Unavailable(
                "render worker crashed".to_string(),
            )),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_crop(
        &self,
        path: &Path,
        page: u32,
        epoch: u32,
        ink_rev: u64,
        display_width_pt: f32,
        display_height_pt: f32,
        display_rect: [f32; 4],
        scale: f32,
        transparent: bool,
        annotations: bool,
    ) -> Result<RgbaImage, RenderError> {
        let (reply_tx, reply_rx) = mpsc::channel();
        let job = Job::Crop {
            path: path.to_path_buf(),
            page,
            epoch,
            ink_rev,
            display_width_pt,
            display_height_pt,
            display_rect,
            scale,
            transparent,
            annotations,
            reply: reply_tx,
        };
        let low_priority = job_is_thumbnail(&job);
        self.send_job(job, low_priority)?;
        match reply_rx.recv_timeout(JOB_TIMEOUT) {
            Ok(Reply::Crop(result)) => result,
            Ok(Reply::Tile(_)) => Err(RenderError::InternalMismatch),
            Err(RecvTimeoutError::Timeout) => Err(RenderError::Timeout),
            Err(RecvTimeoutError::Disconnected) => Err(RenderError::Unavailable(
                "render worker crashed".to_string(),
            )),
        }
    }

    fn send_job(&self, job: Job, low_priority: bool) -> Result<(), RenderError> {
        let senders = if low_priority {
            &self.low_senders
        } else {
            &self.senders
        };
        if senders.is_empty() {
            return Err(RenderError::Unavailable(
                self.availability
                    .as_ref()
                    .err()
                    .cloned()
                    .unwrap_or_else(|| "no render workers".to_string()),
            ));
        }
        let index = self.next.fetch_add(1, Ordering::Relaxed) % senders.len();
        senders[index]
            .send(job)
            .map_err(|_| RenderError::Unavailable("render worker is gone".to_string()))
    }
}

fn job_is_thumbnail(job: &Job) -> bool {
    matches!(job, Job::Crop { scale, transparent, .. } if *scale <= 0.35 && !*transparent)
}

fn worker_loop(
    pdfium: Pdfium,
    receiver: Receiver<Job>,
    low_receiver: Receiver<Job>,
    cache_bytes: u64,
) {
    tracing::info!("render worker ready");
    // The worker owns the process-global Pdfium for its whole lifetime. Leaking
    // the handle lets the parsed-document cache hold `PdfDocument<'static>`
    // without a self-referential struct.
    let pdfium: &'static Pdfium = Box::leak(Box::new(pdfium));
    let mut doc_cache = DocCache::default();
    let page_cache: PageCache = Cache::builder()
        .weigher(|_key: &PageImageKey, image: &Arc<RgbaImage>| {
            (image.width() as u64)
                .saturating_mul(image.height() as u64)
                .saturating_mul(4)
                .min(u32::MAX as u64) as u32
        })
        .max_capacity(cache_bytes.max(1))
        .build();
    loop {
        let job = loop {
            if let Ok(job) = receiver.try_recv() {
                break job;
            }
            if let Ok(job) = low_receiver.try_recv() {
                break job;
            }
            match receiver.recv_timeout(Duration::from_millis(25)) {
                Ok(job) => break job,
                Err(RecvTimeoutError::Timeout) => {
                    match low_receiver.recv_timeout(Duration::from_millis(25)) {
                        Ok(job) => break job,
                        Err(RecvTimeoutError::Timeout) => continue,
                        Err(RecvTimeoutError::Disconnected) => match receiver.recv() {
                            Ok(job) => break job,
                            Err(_) => return,
                        },
                    }
                }
                Err(RecvTimeoutError::Disconnected) => match low_receiver.recv() {
                    Ok(job) => break job,
                    Err(_) => return,
                },
            }
        };
        match job {
            Job::Tile {
                path,
                page,
                epoch,
                display_width_pt,
                display_height_pt,
                scale,
                tile_x,
                tile_y,
                reply,
            } => {
                let result = tile_job(
                    pdfium,
                    &page_cache,
                    &mut doc_cache,
                    &path,
                    page,
                    epoch,
                    display_width_pt,
                    display_height_pt,
                    scale,
                    tile_x,
                    tile_y,
                );
                let _ = reply.send(Reply::Tile(result));
            }
            Job::Crop {
                path,
                page,
                epoch,
                ink_rev,
                display_width_pt,
                display_height_pt,
                display_rect,
                scale,
                transparent,
                annotations,
                reply,
            } => {
                let result = crop_job(
                    pdfium,
                    &page_cache,
                    &mut doc_cache,
                    &path,
                    page,
                    epoch,
                    ink_rev,
                    display_width_pt,
                    display_height_pt,
                    display_rect,
                    scale,
                    transparent,
                    annotations,
                );
                let _ = reply.send(Reply::Crop(result));
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn tile_job(
    pdfium: &'static Pdfium,
    page_cache: &PageCache,
    doc_cache: &mut DocCache,
    path: &Path,
    page: u32,
    epoch: u32,
    display_width_pt: f32,
    display_height_pt: f32,
    scale: f32,
    tile_x: u32,
    tile_y: u32,
) -> Result<Vec<u8>, RenderError> {
    let (render_w, render_h, factor) =
        capped_render_size(display_width_pt, display_height_pt, scale);
    // Tiles intentionally exclude PDF annotations: the client overlays the
    // CRDT stroke layer, so baking annotations into the tile would double-draw
    // (and ghost at sub-pixel scale). `/crop` keeps annotations for Obsidian.
    let image = cached_page_image(
        pdfium, page_cache, doc_cache, path, page, epoch, 0, render_w, render_h, false, false,
    )?;
    let full_w = (display_width_pt * scale).ceil().max(1.0);
    let full_h = (display_height_pt * scale).ceil().max(1.0);
    let left = ((tile_x * TILE_PX) as f32 * factor).floor().max(0.0) as u32;
    let top = ((tile_y * TILE_PX) as f32 * factor).floor().max(0.0) as u32;
    let right = ((((tile_x + 1) * TILE_PX) as f32).min(full_w) * factor)
        .ceil()
        .min(image.width() as f32) as u32;
    let bottom = ((((tile_y + 1) * TILE_PX) as f32).min(full_h) * factor)
        .ceil()
        .min(image.height() as f32) as u32;
    if right <= left || bottom <= top {
        return Err(RenderError::InvalidRect);
    }
    let cropped =
        image::imageops::crop_imm(image.as_ref(), left, top, right - left, bottom - top).to_image();
    // Edge tiles are smaller than 512 source pixels. Resize them to their true
    // on-screen size and pad the rest with transparency; stretching them to
    // 512×512 would distort content at the right/bottom page edge.
    let out_w = (((right - left) as f32) / factor)
        .round()
        .clamp(1.0, TILE_PX as f32) as u32;
    let out_h = (((bottom - top) as f32) / factor)
        .round()
        .clamp(1.0, TILE_PX as f32) as u32;
    let resized = image::imageops::resize(&cropped, out_w, out_h, FilterType::Triangle);
    let tile = if out_w == TILE_PX && out_h == TILE_PX {
        resized
    } else {
        let mut padded = RgbaImage::new(TILE_PX, TILE_PX);
        image::imageops::replace(&mut padded, &resized, 0, 0);
        padded
    };
    encode_webp(&tile)
}

#[allow(clippy::too_many_arguments)]
fn crop_job(
    pdfium: &'static Pdfium,
    page_cache: &PageCache,
    doc_cache: &mut DocCache,
    path: &Path,
    page: u32,
    epoch: u32,
    ink_rev: u64,
    display_width_pt: f32,
    display_height_pt: f32,
    display_rect: [f32; 4],
    scale: f32,
    transparent: bool,
    annotations: bool,
) -> Result<RgbaImage, RenderError> {
    let (render_w, render_h, factor) =
        capped_render_size(display_width_pt, display_height_pt, scale);
    // pdfium does not propagate alpha for ordinary page content, so render on
    // white and key it out afterwards. This keeps anti-aliased text/ink edges
    // smooth and yields a genuinely transparent PNG for Obsidian.
    let image = cached_page_image(
        pdfium,
        page_cache,
        doc_cache,
        path,
        page,
        epoch,
        ink_rev,
        render_w,
        render_h,
        false,
        annotations,
    )?;
    let image = if transparent {
        Arc::new(white_to_alpha((*image).clone()))
    } else {
        image
    };
    let left = (display_rect[0] * scale * factor).floor().max(0.0) as u32;
    let top = (display_rect[1] * scale * factor).floor().max(0.0) as u32;
    let right = ((display_rect[0] + display_rect[2]) * scale * factor).ceil() as u32;
    let bottom = ((display_rect[1] + display_rect[3]) * scale * factor).ceil() as u32;
    let width = right
        .saturating_sub(left)
        .min(image.width().saturating_sub(left));
    let height = bottom
        .saturating_sub(top)
        .min(image.height().saturating_sub(top));
    if width == 0 || height == 0 {
        return Err(RenderError::InvalidRect);
    }
    Ok(image::imageops::crop_imm(image.as_ref(), left, top, width, height).to_image())
}

/// Fetch a full-page render from the LRU, or render and insert it. The cache
/// key uses the document epoch/ink revision rather than file mtime: incremental
/// bakes append bytes but must not invalidate annotation-free tile renders.
#[allow(clippy::too_many_arguments)]
fn cached_page_image(
    pdfium: &'static Pdfium,
    cache: &PageCache,
    doc_cache: &mut DocCache,
    path: &Path,
    page: u32,
    epoch: u32,
    ink_rev: u64,
    render_w: u32,
    render_h: u32,
    transparent: bool,
    annotations: bool,
) -> Result<Arc<RgbaImage>, RenderError> {
    let key = PageImageKey {
        path: path.to_path_buf(),
        page,
        render_w,
        render_h,
        annotations,
        transparent,
        epoch,
        ink_rev,
    };
    if let Some(image) = cache.get(&key) {
        return Ok(image);
    }
    let started = Instant::now();
    let image = Arc::new(render_page_image(
        pdfium,
        doc_cache,
        path,
        page,
        epoch,
        ink_rev,
        render_w,
        render_h,
        transparent,
        annotations,
    )?);
    tracing::debug!(
        path = %path.display(),
        page,
        render_w,
        render_h,
        annotations,
        elapsed_ms = started.elapsed().as_millis() as u64,
        "page render cache miss"
    );
    cache.insert(key, image.clone());
    Ok(image)
}

#[allow(clippy::too_many_arguments)]
fn render_page_image(
    pdfium: &'static Pdfium,
    doc_cache: &mut DocCache,
    path: &Path,
    page: u32,
    epoch: u32,
    ink_rev: u64,
    render_w: u32,
    render_h: u32,
    transparent: bool,
    annotations: bool,
) -> Result<RgbaImage, RenderError> {
    let effective_ink_rev = if annotations { ink_rev } else { 0 };
    let slot = if annotations {
        &mut doc_cache.annotations
    } else {
        &mut doc_cache.tiles
    };
    let reused = slot
        .as_ref()
        .map(|entry| {
            entry.path == path && entry.epoch == epoch && entry.ink_rev == effective_ink_rev
        })
        .unwrap_or(false);
    if !reused {
        let document = pdfium
            .load_pdf_from_file(path, None)
            .map_err(RenderError::Pdfium)?;
        *slot = Some(DocEntry {
            path: path.to_path_buf(),
            epoch,
            ink_rev: effective_ink_rev,
            document,
        });
    }
    let document = &slot
        .as_ref()
        .expect("document cache populated above")
        .document;
    let page_index = page.checked_sub(1).ok_or(RenderError::PageNotFound(page))? as u16;
    let page = document
        .pages()
        .get(page_index)
        .map_err(|_| RenderError::PageNotFound(page))?;
    let clear = if transparent {
        PdfColor::new(0, 0, 0, 0)
    } else {
        PdfColor::WHITE
    };
    let config = PdfRenderConfig::new()
        .set_target_size(render_w as i32, render_h as i32)
        .clear_before_rendering(true)
        .set_clear_color(clear)
        .render_annotations(annotations);
    let bitmap = page
        .render_with_config(&config)
        .map_err(RenderError::Pdfium)?;
    Ok(bitmap.as_image().to_rgba8())
}

/// Convert a white-backed RGBA image into a transparent one (white key).
fn white_to_alpha(mut image: RgbaImage) -> RgbaImage {
    for pixel in image.pixels_mut() {
        let [r, g, b, _] = pixel.0;
        let darkest = r.min(g).min(b);
        let alpha = 255 - darkest;
        if alpha == 0 {
            *pixel = image::Rgba([0, 0, 0, 0]);
            continue;
        }
        let unpremultiply = |channel: u8| -> u8 {
            let value = (i32::from(channel) - 255) * 255 / i32::from(alpha) + 255;
            value.clamp(0, 255) as u8
        };
        *pixel = image::Rgba([unpremultiply(r), unpremultiply(g), unpremultiply(b), alpha]);
    }
    image
}

fn capped_render_size(width_pt: f32, height_pt: f32, scale: f32) -> (u32, u32, f32) {
    let desired_w = (width_pt.max(1.0) * scale).max(1.0);
    let desired_h = (height_pt.max(1.0) * scale).max(1.0);
    let longest = desired_w.max(desired_h);
    let mut factor = if longest > MAX_RENDER_DIMENSION as f32 {
        MAX_RENDER_DIMENSION as f32 / longest
    } else {
        1.0
    };
    let pixels = desired_w * desired_h * factor * factor;
    if pixels > MAX_RENDER_PIXELS {
        factor *= (MAX_RENDER_PIXELS / pixels).sqrt();
    }
    (
        (desired_w * factor).ceil().max(1.0) as u32,
        (desired_h * factor).ceil().max(1.0) as u32,
        factor,
    )
}

fn bind_pdfium(library_dir: Option<&Path>) -> Result<Pdfium, String> {
    let dir: PathBuf = library_dir
        .map(Path::to_path_buf)
        .or_else(|| {
            std::env::var("INKLAYER_PDFIUM_PATH")
                .ok()
                .map(PathBuf::from)
        })
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
    let library = Pdfium::pdfium_platform_library_name_at_path(&dir);
    let bindings = Pdfium::bind_to_library(&library)
        .or_else(|error| {
            tracing::debug!(?error, ?library, "falling back to system pdfium");
            Pdfium::bind_to_system_library()
        })
        .map_err(|error| error.to_string())?;
    Ok(Pdfium::new(bindings))
}

pub fn encode_webp(image: &RgbaImage) -> Result<Vec<u8>, RenderError> {
    let mut out = Vec::with_capacity(64 * 1024);
    image::codecs::webp::WebPEncoder::new_lossless(&mut out)
        .write_image(
            image.as_raw(),
            image.width(),
            image.height(),
            ExtendedColorType::Rgba8,
        )
        .map_err(|error| RenderError::Image(error.to_string()))?;
    Ok(out)
}

pub fn encode_png(image: &RgbaImage) -> Result<Vec<u8>, RenderError> {
    let mut out = Vec::with_capacity(64 * 1024);
    image::codecs::png::PngEncoder::new(&mut out)
        .write_image(
            image.as_raw(),
            image.width(),
            image.height(),
            ExtendedColorType::Rgba8,
        )
        .map_err(|error| RenderError::Image(error.to_string()))?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn render_size_is_capped() {
        let (width, height, factor) = capped_render_size(612.0, 792.0, 16.0);
        assert!(width <= MAX_RENDER_DIMENSION);
        assert!(height <= MAX_RENDER_DIMENSION);
        assert!((width as u64 * height as u64) <= 8_100_000);
        assert!(factor < 1.0);
    }

    #[test]
    fn render_size_is_unscaled_when_small() {
        let (width, height, factor) = capped_render_size(612.0, 792.0, 1.0);
        assert_eq!(width, 612);
        assert_eq!(height, 792);
        assert_eq!(factor, 1.0);
    }
}
