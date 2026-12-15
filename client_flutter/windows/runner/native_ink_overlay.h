#ifndef RUNNER_NATIVE_INK_OVERLAY_H_
#define RUNNER_NATIVE_INK_OVERLAY_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <windows.h>

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace Gdiplus {
class Bitmap;
class Graphics;
}  // namespace Gdiplus

// Transparent native wet-ink overlay for Windows.
//
// The Flutter view window is subclassed so stylus/mouse events inside the
// exported canvas rect are consumed before Flutter. A layered child window
// draws the wet stroke above the Flutter surface with GDI+, and finalized
// points are sent back to Dart in canonical PDF coordinates.
class NativeInkOverlay {
 public:
  NativeInkOverlay(
      HWND flutter_view,
      HWND owner,
      flutter::MethodChannel<flutter::EncodableValue>* channel);
  ~NativeInkOverlay();

  NativeInkOverlay(const NativeInkOverlay&) = delete;
  NativeInkOverlay& operator=(const NativeInkOverlay&) = delete;

  void Configure(const flutter::EncodableMap& args);

 private:
  static LRESULT CALLBACK SubclassProc(HWND window, UINT message,
                                       WPARAM wparam, LPARAM lparam);
  LRESULT HandleMessage(HWND window, UINT message, WPARAM wparam,
                        LPARAM lparam);
  void BeginStroke();
  bool HandleSample(float view_x, float view_y, float pressure,
                    ULONGLONG tick = 0);
  void HandlePenHistory(UINT32 pointer_id);
  void FinishStroke(bool commit);
  void ClearStroke();
  void UpdateRect(int left, int top, int width, int height);
  bool CreateBackBuffer(int width, int height);
  void DestroyBackBuffer();
  void ClearBuffer();
  void DrawDot(float x, float y, float draw_pressure);
  void DrawSegment(float x0, float y0, float x1, float y1, float pressure);
  float FilterPressure(float raw, ULONGLONG tick);
  float ShapedPressure(float pressure) const;
  void Present(const RECT* dirty);
  void SendCommit();
  void MaybeSendLive();
  bool InsideCanvas(float x, float y) const;
  float CanvasScale() const;

  HWND flutter_view_ = nullptr;
  HWND owner_ = nullptr;
  HWND overlay_ = nullptr;
  WNDPROC original_proc_ = nullptr;
  flutter::MethodChannel<flutter::EncodableValue>* channel_ = nullptr;

  bool enabled_ = false;
  bool active_ = false;
  bool mouse_active_ = false;
  bool pointer_active_ = false;
  bool has_point_ = false;

  float matrix_[6] = {1, 0, 0, 1, 0, 0};  // a,c,e,b,d,f canonical -> client px
  int rect_left_ = 0;
  int rect_top_ = 0;
  int rect_width_ = 0;
  int rect_height_ = 0;
  int color_ = 0xff111827;
  float width_ = 2.2f;
  double pressure_exponent_ = 1.0;
  double pressure_gain_ = 1.0;

  HDC mem_dc_ = nullptr;
  HBITMAP dib_ = nullptr;
  HGDIOBJ old_bitmap_ = nullptr;
  void* bits_ = nullptr;
  int buffer_width_ = 0;
  int buffer_height_ = 0;
  Gdiplus::Bitmap* bitmap_ = nullptr;
  Gdiplus::Graphics* graphics_ = nullptr;

  ULONG_PTR gdiplus_token_ = 0;

  struct Point {
    double x;
    double y;
    float pressure;
    int t;
  };
  std::vector<Point> points_;
  std::string stroke_id_;
  double last_canonical_x_ = 0;
  double last_canonical_y_ = 0;
  float last_draw_pressure_ = 0.5f;
  float last_view_x_ = 0;
  float last_view_y_ = 0;
  float last_pressure_ = 0.5f;
  float pressure_speed_ = 0;
  ULONGLONG last_pressure_tick_ = 0;
  ULONGLONG down_tick_ = 0;
  ULONGLONG last_live_tick_ = 0;
  ULONGLONG last_present_tick_ = 0;
  RECT pending_dirty_ = {};
  bool has_pending_dirty_ = false;
};

#endif  // RUNNER_NATIVE_INK_OVERLAY_H_
