#include "native_ink_overlay.h"

#include <flutter/standard_method_codec.h>
#include <gdiplus.h>
#include <windowsx.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <vector>

#pragma comment(lib, "gdiplus.lib")

using namespace Gdiplus;

namespace {
NativeInkOverlay* g_overlay = nullptr;
constexpr wchar_t kOverlayClass[] = L"VesselInkOverlayWindow";

// Pressure conditioning, mirrored from `PressureShaper` and
// `applyPressureContrast` in the Dart client so the overlay's wet ink and the
// committed stroke cannot disagree.
constexpr double kPi = 3.14159265358979323846;
constexpr double kPressureMinCutoffHz = 2.0;
constexpr double kPressureSpeedGain = 2.0;
constexpr double kPressureSpeedCutoffHz = 8.0;

template <typename T>
const T* Arg(const flutter::EncodableMap& args, const char* key) {
  const auto found = args.find(flutter::EncodableValue(key));
  if (found == args.end()) return nullptr;
  return std::get_if<T>(&found->second);
}

double ArgNumber(const flutter::EncodableMap& args, const char* key,
                 double fallback) {
  if (const auto value = Arg<double>(args, key)) return *value;
  if (const auto value = Arg<int64_t>(args, key)) {
    return static_cast<double>(*value);
  }
  return fallback;
}

float Clamp01(double value) {
  return static_cast<float>(std::max(0.0, std::min(1.0, value)));
}

float PressureAlpha(double cutoff_hz, double dt_seconds) {
  if (!(cutoff_hz > 0)) return 1.0f;
  return static_cast<float>(
      1.0 - std::exp(-2.0 * kPi * cutoff_hz * dt_seconds));
}

// Endpoint-preserving contrast around 0.5; must match the Dart client.
float ApplyPressureContrast(float pressure, double gain) {
  const float p = Clamp01(pressure);
  const float weight =
      static_cast<float>(std::max(-1.0, std::min(1.0, gain - 1.0)));
  if (weight == 0) return p;
  const float smooth = p * p * (3.0f - 2.0f * p);
  return Clamp01(p + weight * (smooth - p));
}

// 32 hex characters in UUID layout. SyncController hex-decodes the id after
// stripping hyphens, matching the Android overlay's UUID.toString().
std::string NewStrokeId() {
  static std::atomic<uint64_t> counter{0};
  uint64_t seed = GetTickCount64() ^
                  (counter.fetch_add(1) * 0x9E3779B97F4A7C15ull);
  seed += 0x9E3779B97F4A7C15ull;
  uint64_t a = seed;
  a = (a ^ (a >> 30)) * 0xBF58476D1CE4E5B9ull;
  a = (a ^ (a >> 27)) * 0x94D049BB133111EBull;
  a ^= a >> 31;
  uint64_t b = a * 0x2545F4914F6CDD1Dull;
  char buffer[40];
  std::snprintf(buffer, sizeof(buffer), "%08llx-%04llx-%04llx-%04llx-%012llx",
                static_cast<unsigned long long>(a >> 32),
                static_cast<unsigned long long>((a >> 16) & 0xffff),
                static_cast<unsigned long long>(a & 0xffff),
                static_cast<unsigned long long>(b >> 48),
                static_cast<unsigned long long>(b & 0xffffffffffffull));
  return std::string(buffer);
}

BYTE AlphaOf(int argb) { return static_cast<BYTE>((argb >> 24) & 0xff); }
BYTE RedOf(int argb) { return static_cast<BYTE>((argb >> 16) & 0xff); }
BYTE GreenOf(int argb) { return static_cast<BYTE>((argb >> 8) & 0xff); }
BYTE BlueOf(int argb) { return static_cast<BYTE>(argb & 0xff); }

}  // namespace

NativeInkOverlay::NativeInkOverlay(
    HWND flutter_view,
    HWND owner,
    flutter::MethodChannel<flutter::EncodableValue>* channel)
    : flutter_view_(flutter_view), owner_(owner), channel_(channel) {
  g_overlay = this;
  GdiplusStartupInput input;
  GdiplusStartup(&gdiplus_token_, &input, nullptr);

  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = DefWindowProcW;
  wc.hInstance = GetModuleHandle(nullptr);
  wc.lpszClassName = kOverlayClass;
  RegisterClassExW(&wc);

  // A layered sibling of the Flutter view under the top-level window. Being a
  // sibling (rather than a child of the Flutter HWND) keeps us above the
  // swapchain surface while still following the top-level window. WS_EX_TRANSPARENT
  // lets mouse input reach the subclassed Flutter view.
  const DWORD ex_style =
      WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE;
  overlay_ = CreateWindowExW(ex_style, kOverlayClass, L"", WS_CHILD, 0, 0, 0,
                             0, owner_, nullptr, GetModuleHandle(nullptr),
                             nullptr);
  if (overlay_ != nullptr) {
    ShowWindow(overlay_, SW_HIDE);
  }

  original_proc_ = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(
      flutter_view_, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(SubclassProc)));
}

NativeInkOverlay::~NativeInkOverlay() {
  FinishStroke(false);
  if (flutter_view_ != nullptr && original_proc_ != nullptr) {
    SetWindowLongPtrW(flutter_view_, GWLP_WNDPROC,
                      reinterpret_cast<LONG_PTR>(original_proc_));
  }
  if (overlay_ != nullptr) {
    DestroyWindow(overlay_);
    overlay_ = nullptr;
  }
  DestroyBackBuffer();
  if (gdiplus_token_ != 0) {
    GdiplusShutdown(gdiplus_token_);
  }
  g_overlay = nullptr;
}

void NativeInkOverlay::Configure(const flutter::EncodableMap& args) {
  const bool enabled = Arg<bool>(args, "enabled") != nullptr &&
                       *Arg<bool>(args, "enabled");
  if (!enabled && active_) FinishStroke(false);
  enabled_ = enabled;

  if (const auto matrix = Arg<flutter::EncodableList>(args, "matrix")) {
    if (matrix->size() >= 6) {
      for (int i = 0; i < 6; ++i) {
        const auto& value = matrix->at(i);
        if (const auto number = std::get_if<double>(&value)) {
          matrix_[i] = static_cast<float>(*number);
        } else if (const auto integer = std::get_if<int64_t>(&value)) {
          matrix_[i] = static_cast<float>(*integer);
        }
      }
    }
  }
  if (const auto rect = Arg<flutter::EncodableList>(args, "rect")) {
    if (rect->size() >= 4) {
      const auto number = [&rect](size_t index, double fallback) {
        const auto& value = rect->at(index);
        if (const auto d = std::get_if<double>(&value)) return *d;
        if (const auto i = std::get_if<int64_t>(&value)) {
          return static_cast<double>(*i);
        }
        return fallback;
      };
      UpdateRect(static_cast<int>(std::lround(number(0, 0))),
                 static_cast<int>(std::lround(number(1, 0))),
                 static_cast<int>(std::lround(number(2, 0))),
                 static_cast<int>(std::lround(number(3, 0))));
    }
  }
  const double color = ArgNumber(args, "color", color_);
  if (color >= 0) color_ = static_cast<int>(std::lround(color));
  width_ = static_cast<float>(std::max(0.2, ArgNumber(args, "width", width_)));
  pressure_exponent_ =
      std::max(0.05, std::min(4.0, ArgNumber(args, "pressureExponent",
                                             pressure_exponent_)));
  pressure_gain_ = std::max(
      0.1, std::min(4.0, ArgNumber(args, "pressureGain", pressure_gain_)));

  if (!enabled_ || rect_width_ <= 0 || rect_height_ <= 0) {
    if (overlay_ != nullptr) ShowWindow(overlay_, SW_HIDE);
    ClearStroke();
  } else if (overlay_ != nullptr) {
    // Keep the layered window hidden while idle. A full-canvas layered child
    // makes DWM composite an extra surface every frame, which is pure overhead
    // when no stroke is being drawn. Input still arrives at the parent window.
    if (active_) {
      ShowWindow(overlay_, SW_SHOWNOACTIVATE);
      Present(nullptr);
    }
  }
}

void NativeInkOverlay::UpdateRect(int left, int top, int width, int height) {
  if (left == rect_left_ && top == rect_top_ && width == rect_width_ &&
      height == rect_height_) {
    return;
  }
  rect_left_ = left;
  rect_top_ = top;
  rect_width_ = std::max(0, width);
  rect_height_ = std::max(0, height);
  ClearStroke();
  if (rect_width_ <= 0 || rect_height_ <= 0) {
    if (overlay_ != nullptr) ShowWindow(overlay_, SW_HIDE);
    return;
  }
  if (!CreateBackBuffer(rect_width_, rect_height_)) {
    if (overlay_ != nullptr) ShowWindow(overlay_, SW_HIDE);
    return;
  }
  POINT view_origin{0, 0};
  MapWindowPoints(flutter_view_, owner_, &view_origin, 1);
  SetWindowPos(overlay_, HWND_TOP, view_origin.x + rect_left_,
               view_origin.y + rect_top_, rect_width_, rect_height_,
               SWP_NOACTIVATE);
  ShowWindow(overlay_, SW_HIDE);
  ClearBuffer();
}

bool NativeInkOverlay::CreateBackBuffer(int width, int height) {
  if (graphics_ != nullptr && buffer_width_ == width &&
      buffer_height_ == height) {
    return true;
  }
  DestroyBackBuffer();
  HDC screen = GetDC(nullptr);
  mem_dc_ = CreateCompatibleDC(screen);
  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = width;
  info.bmiHeader.biHeight = -height;
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  dib_ = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits_, nullptr, 0);
  ReleaseDC(nullptr, screen);
  if (mem_dc_ == nullptr || dib_ == nullptr || bits_ == nullptr) {
    DestroyBackBuffer();
    return false;
  }
  old_bitmap_ = SelectObject(mem_dc_, dib_);
  buffer_width_ = width;
  buffer_height_ = height;

  const int stride = width * 4;
  bitmap_ = new Bitmap(width, height, stride, PixelFormat32bppPARGB,
                       static_cast<BYTE*>(bits_));
  if (bitmap_ == nullptr) {
    DestroyBackBuffer();
    return false;
  }
  graphics_ = new Graphics(bitmap_);
  if (graphics_ == nullptr) {
    DestroyBackBuffer();
    return false;
  }
  graphics_->SetSmoothingMode(SmoothingModeAntiAlias);
  graphics_->SetPixelOffsetMode(PixelOffsetModeHalf);
  ClearBuffer();
  return true;
}

void NativeInkOverlay::DestroyBackBuffer() {
  delete graphics_;
  graphics_ = nullptr;
  delete bitmap_;
  bitmap_ = nullptr;
  if (mem_dc_ != nullptr && old_bitmap_ != nullptr) {
    SelectObject(mem_dc_, old_bitmap_);
  }
  old_bitmap_ = nullptr;
  if (dib_ != nullptr) {
    DeleteObject(dib_);
    dib_ = nullptr;
  }
  if (mem_dc_ != nullptr) {
    DeleteDC(mem_dc_);
    mem_dc_ = nullptr;
  }
  bits_ = nullptr;
  buffer_width_ = 0;
  buffer_height_ = 0;
}

void NativeInkOverlay::ClearBuffer() {
  if (graphics_ == nullptr) return;
  graphics_->Clear(Color(0, 0, 0, 0));
}

bool NativeInkOverlay::InsideCanvas(float x, float y) const {
  return x >= static_cast<float>(rect_left_) &&
         x <= static_cast<float>(rect_left_ + rect_width_) &&
         y >= static_cast<float>(rect_top_) &&
         y <= static_cast<float>(rect_top_ + rect_height_);
}

float NativeInkOverlay::CanvasScale() const {
  const double det = static_cast<double>(matrix_[0]) * matrix_[3] -
                     static_cast<double>(matrix_[1]) * matrix_[2];
  return static_cast<float>(std::sqrt(std::abs(det)));
}

void NativeInkOverlay::BeginStroke() {
  ClearStroke();
  active_ = true;
  has_point_ = false;
  stroke_id_ = NewStrokeId();
  down_tick_ = GetTickCount64();
  last_live_tick_ = 0;
  last_pressure_ = 0.5f;
  pressure_speed_ = 0;
  last_pressure_tick_ = 0;
  if (overlay_ != nullptr) ShowWindow(overlay_, SW_SHOWNOACTIVATE);
}

void NativeInkOverlay::ClearStroke() {
  active_ = false;
  mouse_active_ = false;
  pointer_active_ = false;
  has_point_ = false;
  points_.clear();
  last_view_x_ = 0;
  last_view_y_ = 0;
  last_pressure_ = 0.5f;
  last_draw_pressure_ = 0.5f;
  pressure_speed_ = 0;
  last_pressure_tick_ = 0;
  has_pending_dirty_ = false;
  last_present_tick_ = 0;
  ClearBuffer();
  if (overlay_ != nullptr) {
    Present(nullptr);
    ShowWindow(overlay_, SW_HIDE);
  }
}

bool NativeInkOverlay::HandleSample(float view_x, float view_y,
                                    float pressure, ULONGLONG tick) {
  if (!enabled_ || rect_width_ <= 0 || rect_height_ <= 0) return false;
  const ULONGLONG sample_tick = tick != 0 ? tick : GetTickCount64();
  if (!has_point_) {
    has_point_ = true;
    last_view_x_ = view_x;
    last_view_y_ = view_y;
    last_pressure_ = FilterPressure(pressure, sample_tick);
  } else {
    const float ddx = view_x - last_view_x_;
    const float ddy = view_y - last_view_y_;
    // Screen-space dedupe: 0.25 px, matching the Flutter/Android paths.
    if (ddx * ddx + ddy * ddy < 0.0625f) return true;
    last_pressure_ = FilterPressure(pressure, sample_tick);
  }

  const double a = matrix_[0];
  const double b = matrix_[1];
  const double c = matrix_[2];
  const double d = matrix_[3];
  const double e = matrix_[4];
  const double f = matrix_[5];
  const double det = a * d - b * c;
  if (std::abs(det) < 1e-6) return false;
  const double dx = view_x - e;
  const double dy = view_y - f;
  const double canonical_x = (d * dx - b * dy) / det;
  const double canonical_y = (-c * dx + a * dy) / det;
  if (!std::isfinite(canonical_x) || !std::isfinite(canonical_y)) return false;

  const float draw_pressure = ShapedPressure(last_pressure_);
  const ULONGLONG elapsed =
      sample_tick > down_tick_ ? sample_tick - down_tick_ : 0;
  const int t = static_cast<int>(std::min<ULONGLONG>(elapsed, 65535));
  points_.push_back(Point{canonical_x, canonical_y, last_pressure_, t});

  const float local_x =
      static_cast<float>(a * canonical_x + c * canonical_y + e) -
      static_cast<float>(rect_left_);
  const float local_y =
      static_cast<float>(b * canonical_x + d * canonical_y + f) -
      static_cast<float>(rect_top_);

  if (points_.size() == 1) {
    ClearBuffer();
    DrawDot(local_x, local_y, draw_pressure);
  } else {
    const float prev_x =
        static_cast<float>(a * last_canonical_x_ + c * last_canonical_y_ + e) -
        static_cast<float>(rect_left_);
    const float prev_y =
        static_cast<float>(b * last_canonical_x_ + d * last_canonical_y_ + f) -
        static_cast<float>(rect_top_);
    // Per-segment width: no pressure buckets here, GDI+ can draw the exact
    // interpolated width, so the live overlay is as smooth as the baked outline.
    DrawSegment(prev_x, prev_y, local_x, local_y,
                (last_draw_pressure_ + draw_pressure) * 0.5f);
  }

  float prev_local_x = local_x;
  float prev_local_y = local_y;
  if (points_.size() > 1) {
    prev_local_x =
        static_cast<float>(a * last_canonical_x_ + c * last_canonical_y_ + e) -
        static_cast<float>(rect_left_);
    prev_local_y =
        static_cast<float>(b * last_canonical_x_ + d * last_canonical_y_ + f) -
        static_cast<float>(rect_top_);
  }
  const LONG margin = static_cast<LONG>(std::max(0.5f, width_ * CanvasScale())) +
                      2;
  RECT dirty{};
  dirty.left = static_cast<LONG>(
                   std::floor(std::min(local_x, prev_local_x))) -
               margin;
  dirty.top = static_cast<LONG>(
                  std::floor(std::min(local_y, prev_local_y))) -
              margin;
  dirty.right = static_cast<LONG>(
                    std::ceil(std::max(local_x, prev_local_x))) +
                margin;
  dirty.bottom = static_cast<LONG>(
                     std::ceil(std::max(local_y, prev_local_y))) +
                 margin;

  last_canonical_x_ = canonical_x;
  last_canonical_y_ = canonical_y;
  last_draw_pressure_ = draw_pressure;
  last_view_x_ = view_x;
  last_view_y_ = view_y;
  MaybeSendLive();

  // Coalesce layered-window uploads to ~120 Hz. The DIB is updated for every
  // sample, but a 240 Hz pen does not need 240 full dirty-region presents.
  if (has_pending_dirty_) {
    pending_dirty_.left = std::min(pending_dirty_.left, dirty.left);
    pending_dirty_.top = std::min(pending_dirty_.top, dirty.top);
    pending_dirty_.right = std::max(pending_dirty_.right, dirty.right);
    pending_dirty_.bottom = std::max(pending_dirty_.bottom, dirty.bottom);
  } else {
    pending_dirty_ = dirty;
    has_pending_dirty_ = true;
  }
  const ULONGLONG now = GetTickCount64();
  if (points_.size() == 1 || last_present_tick_ == 0 ||
      now - last_present_tick_ >= 8) {
    Present(&pending_dirty_);
    has_pending_dirty_ = false;
    last_present_tick_ = now;
  }
  return true;
}

float NativeInkOverlay::FilterPressure(float raw, ULONGLONG tick) {
  float value = std::isfinite(raw) ? Clamp01(raw) : 0.5f;
  // Match the Dart path: a device that reports "no pressure" (0) is drawn at
  // the neutral 0.5 rather than collapsing to a hairline.
  if (!(value > 0)) value = 0.5f;
  if (last_pressure_tick_ == 0) {
    last_pressure_tick_ = tick;
    pressure_speed_ = 0;
    last_pressure_ = value;
    return value;
  }
  const double raw_dt =
      tick > last_pressure_tick_
          ? static_cast<double>(tick - last_pressure_tick_) / 1000.0
          : 0.001;
  last_pressure_tick_ = tick;
  const double dt = std::clamp(raw_dt, 0.001, 0.064);
  const float derivative = static_cast<float>((value - last_pressure_) / dt);
  pressure_speed_ += PressureAlpha(kPressureSpeedCutoffHz, dt) *
                     (derivative - pressure_speed_);
  const double cutoff =
      kPressureMinCutoffHz +
      kPressureSpeedGain * std::abs(static_cast<double>(pressure_speed_));
  const float alpha = PressureAlpha(cutoff, dt);
  last_pressure_ += alpha * (value - last_pressure_);
  return last_pressure_;
}

float NativeInkOverlay::ShapedPressure(float pressure) const {
  const float contrasted =
      ApplyPressureContrast(Clamp01(pressure), pressure_gain_);
  return static_cast<float>(std::pow(contrasted, pressure_exponent_));
}

void NativeInkOverlay::DrawDot(float x, float y, float draw_pressure) {
  if (graphics_ == nullptr) return;
  const float radius =
      width_ * CanvasScale() * 0.5f * (0.2f + 0.8f * draw_pressure);
  SolidBrush brush(Color(255, RedOf(color_), GreenOf(color_), BlueOf(color_)));
  graphics_->FillEllipse(&brush, x - radius, y - radius, radius * 2,
                         radius * 2);
}

void NativeInkOverlay::DrawSegment(float x0, float y0, float x1, float y1,
                                   float pressure) {
  if (graphics_ == nullptr) return;
  const float device_width =
      width_ * CanvasScale() * (0.2f + 0.8f * Clamp01(pressure));
  Pen pen(Color(255, RedOf(color_), GreenOf(color_), BlueOf(color_)),
          std::max(0.5f, device_width));
  pen.SetStartCap(LineCapRound);
  pen.SetEndCap(LineCapRound);
  pen.SetLineJoin(LineJoinRound);
  graphics_->DrawLine(&pen, x0, y0, x1, y1);
}

void NativeInkOverlay::Present(const RECT* dirty) {
  if (overlay_ == nullptr || mem_dc_ == nullptr || bits_ == nullptr ||
      buffer_width_ <= 0 || buffer_height_ <= 0) {
    return;
  }
  BLENDFUNCTION blend{};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = AlphaOf(color_);
  blend.AlphaFormat = AC_SRC_ALPHA;

  if (dirty == nullptr) {
    has_pending_dirty_ = false;
  }

  SIZE size{buffer_width_, buffer_height_};
  POINT source{0, 0};

  if (dirty != nullptr) {
    RECT clipped = *dirty;
    clipped.left = std::max<LONG>(0, clipped.left);
    clipped.top = std::max<LONG>(0, clipped.top);
    clipped.right = std::min<LONG>(buffer_width_, clipped.right);
    clipped.bottom = std::min<LONG>(buffer_height_, clipped.bottom);
    if (clipped.left >= clipped.right || clipped.top >= clipped.bottom) {
      return;
    }
    UPDATELAYEREDWINDOWINFO info{};
    info.cbSize = sizeof(info);
    info.hdcDst = nullptr;
    info.pptDst = nullptr;
    info.psize = &size;
    info.hdcSrc = mem_dc_;
    info.pptSrc = &source;
    info.crKey = 0;
    info.pblend = &blend;
    info.dwFlags = ULW_ALPHA;
    info.prcDirty = &clipped;
    if (UpdateLayeredWindowIndirect(overlay_, &info)) return;
  }

  HDC screen = GetDC(nullptr);
  UpdateLayeredWindow(overlay_, screen, nullptr, &size, mem_dc_, &source, 0,
                     &blend, ULW_ALPHA);
  ReleaseDC(nullptr, screen);
}

void NativeInkOverlay::FinishStroke(bool commit) {
  if (commit) SendCommit();
  ClearStroke();
}

void NativeInkOverlay::SendCommit() {
  if (channel_ == nullptr || points_.empty()) return;
  flutter::EncodableList flat;
  flat.reserve(points_.size() * 4);
  for (const auto& point : points_) {
    flat.emplace_back(point.x);
    flat.emplace_back(point.y);
    flat.emplace_back(static_cast<double>(point.pressure));
    flat.emplace_back(static_cast<int64_t>(point.t));
  }
  flutter::EncodableMap args;
  args[flutter::EncodableValue("strokeId")] = flutter::EncodableValue(stroke_id_);
  args[flutter::EncodableValue("points")] = flutter::EncodableValue(flat);
  channel_->InvokeMethod("commitStroke",
                         std::make_unique<flutter::EncodableValue>(args));
}

void NativeInkOverlay::MaybeSendLive() {
  if (channel_ == nullptr || !active_ || points_.size() < 2) return;
  const ULONGLONG now = GetTickCount64();
  if (last_live_tick_ != 0 && now - last_live_tick_ < 50) return;
  last_live_tick_ = now;

  constexpr size_t kLimit = 384;
  flutter::EncodableList flat;
  const size_t count = points_.size();
  if (count <= kLimit) {
    flat.reserve(count * 4);
    for (const auto& point : points_) {
      flat.emplace_back(point.x);
      flat.emplace_back(point.y);
      flat.emplace_back(static_cast<double>(point.pressure));
      flat.emplace_back(static_cast<int64_t>(point.t));
    }
  } else {
    flat.reserve(kLimit * 4);
    const double stride = static_cast<double>(count - 1) /
                          static_cast<double>(kLimit - 1);
    for (size_t index = 0; index < kLimit - 1; ++index) {
      const auto& point =
          points_[static_cast<size_t>(std::floor(index * stride))];
      flat.emplace_back(point.x);
      flat.emplace_back(point.y);
      flat.emplace_back(static_cast<double>(point.pressure));
      flat.emplace_back(static_cast<int64_t>(point.t));
    }
    const auto& last = points_.back();
    flat.emplace_back(last.x);
    flat.emplace_back(last.y);
    flat.emplace_back(static_cast<double>(last.pressure));
    flat.emplace_back(static_cast<int64_t>(last.t));
  }
  flutter::EncodableMap args;
  args[flutter::EncodableValue("strokeId")] = flutter::EncodableValue(stroke_id_);
  args[flutter::EncodableValue("points")] = flutter::EncodableValue(flat);
  channel_->InvokeMethod("liveStroke",
                         std::make_unique<flutter::EncodableValue>(args));
}

void NativeInkOverlay::HandlePenHistory(UINT32 pointer_id) {
  UINT32 count = 0;
  if (!GetPointerPenInfoHistory(pointer_id, &count, nullptr) || count == 0) {
    return;
  }
  count = std::min<UINT32>(count, 128);
  std::vector<POINTER_PEN_INFO> history(count);
  if (!GetPointerPenInfoHistory(pointer_id, &count, history.data())) return;
  std::sort(history.begin(), history.begin() + count,
            [](const POINTER_PEN_INFO& left, const POINTER_PEN_INFO& right) {
              return left.pointerInfo.PerformanceCount <
                     right.pointerInfo.PerformanceCount;
            });
  // Coalesced history samples arrive in one message, so give each its real
  // timestamp: the pressure filter and the stroke `t` values both depend on
  // the interval, not on the message tick.
  LARGE_INTEGER frequency{};
  QueryPerformanceFrequency(&frequency);
  const ULONGLONG now = GetTickCount64();
  const LONGLONG newest =
      static_cast<LONGLONG>(history[count - 1].pointerInfo.PerformanceCount);
  auto tick_for = [&](LONGLONG performance_count) -> ULONGLONG {
    if (frequency.QuadPart <= 0) return now;
    const LONGLONG delta_ms =
        (performance_count - newest) * 1000 / frequency.QuadPart;
    const LONGLONG tick = static_cast<LONGLONG>(now) + delta_ms;
    return tick > 0 ? static_cast<ULONGLONG>(tick) : 0;
  };
  for (UINT32 index = 0; index < count; ++index) {
    POINT point{history[index].pointerInfo.ptPixelLocation.x,
                history[index].pointerInfo.ptPixelLocation.y};
    ScreenToClient(flutter_view_, &point);
    float pressure = last_pressure_;
    if ((history[index].penMask & PEN_MASK_PRESSURE) != 0) {
      pressure = static_cast<float>(history[index].pressure) / 1024.0f;
    }
    HandleSample(static_cast<float>(point.x), static_cast<float>(point.y),
                 pressure,
                 tick_for(static_cast<LONGLONG>(
                     history[index].pointerInfo.PerformanceCount)));
  }
}

LRESULT CALLBACK NativeInkOverlay::SubclassProc(HWND window, UINT message,
                                                WPARAM wparam, LPARAM lparam) {
  if (g_overlay != nullptr) {
    const LRESULT result =
        g_overlay->HandleMessage(window, message, wparam, lparam);
    if (result != -1) return result;
  }
  return CallWindowProcW(
      g_overlay != nullptr ? g_overlay->original_proc_ : DefWindowProcW, window,
      message, wparam, lparam);
}

LRESULT NativeInkOverlay::HandleMessage(HWND window, UINT message,
                                        WPARAM wparam, LPARAM lparam) {
  if (!enabled_) return -1;
  switch (message) {
    case WM_LBUTTONDOWN: {
      if (pointer_active_) return 0;
      const float x = static_cast<float>(GET_X_LPARAM(lparam));
      const float y = static_cast<float>(GET_Y_LPARAM(lparam));
      if (!InsideCanvas(x, y)) return -1;
      BeginStroke();
      SetCapture(window);
      mouse_active_ = true;
      HandleSample(x, y, 1.0f);
      return 0;
    }
    case WM_MOUSEMOVE: {
      if (pointer_active_) return 0;
      if (!mouse_active_) return -1;
      HandleSample(static_cast<float>(GET_X_LPARAM(lparam)),
                   static_cast<float>(GET_Y_LPARAM(lparam)), 1.0f);
      return 0;
    }
    case WM_LBUTTONUP: {
      if (pointer_active_) return 0;
      if (!mouse_active_) return -1;
      HandleSample(static_cast<float>(GET_X_LPARAM(lparam)),
                   static_cast<float>(GET_Y_LPARAM(lparam)), 1.0f);
      mouse_active_ = false;
      ReleaseCapture();
      FinishStroke(true);
      return 0;
    }
    case WM_POINTERDOWN:
    case WM_POINTERUPDATE:
    case WM_POINTERUP: {
      const UINT32 pointer_id = GET_POINTERID_WPARAM(wparam);
      POINTER_INPUT_TYPE type = PT_POINTER;
      if (!GetPointerType(pointer_id, &type)) return -1;
      if (type == PT_MOUSE) {
        // Windows also delivers legacy WM_LBUTTON* for the same mouse input.
        // Flutter's pointer path must not start a second stroke alongside the
        // native overlay's mouse stroke.
        return 0;
      }
      if (type != PT_PEN) {
        // Swallow touch while the pen is down so a palm cannot pan Flutter.
        if (pointer_active_) return 0;
        return -1;
      }
      if (message == WM_POINTERDOWN) {
        POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        ScreenToClient(flutter_view_, &point);
        const float x = static_cast<float>(point.x);
        const float y = static_cast<float>(point.y);
        if (!InsideCanvas(x, y)) return -1;
        if (mouse_active_) {
          mouse_active_ = false;
          ReleaseCapture();
        }
        BeginStroke();
        pointer_active_ = true;
        float pressure = 0.5f;
        POINTER_PEN_INFO info{};
        if (GetPointerPenInfo(pointer_id, &info) &&
            (info.penMask & PEN_MASK_PRESSURE) != 0) {
          pressure = static_cast<float>(info.pressure) / 1024.0f;
        }
        HandleSample(x, y, pressure);
        return 0;
      }
      if (!pointer_active_) return -1;
      if (message == WM_POINTERUPDATE) {
        HandlePenHistory(pointer_id);
        POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        ScreenToClient(flutter_view_, &point);
        float pressure = last_pressure_;
        POINTER_PEN_INFO info{};
        if (GetPointerPenInfo(pointer_id, &info) &&
            (info.penMask & PEN_MASK_PRESSURE) != 0) {
          pressure = static_cast<float>(info.pressure) / 1024.0f;
        }
        HandleSample(static_cast<float>(point.x), static_cast<float>(point.y),
                     pressure);
        return 0;
      }
      POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      ScreenToClient(flutter_view_, &point);
      HandleSample(static_cast<float>(point.x), static_cast<float>(point.y),
                   last_pressure_);
      pointer_active_ = false;
      FinishStroke(true);
      return 0;
    }
    case WM_POINTERCAPTURECHANGED:
      if (pointer_active_) {
        pointer_active_ = false;
        FinishStroke(false);
      }
      return -1;
    case WM_CAPTURECHANGED:
      if (mouse_active_) {
        mouse_active_ = false;
        FinishStroke(false);
      }
      return -1;
    default:
      return -1;
  }
}
