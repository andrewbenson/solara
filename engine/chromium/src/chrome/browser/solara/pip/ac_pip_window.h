// Copyright 2026 Solara. Apache-2.0.

#ifndef CHROME_BROWSER_SOLARA_PIP_AC_PIP_WINDOW_H_
#define CHROME_BROWSER_SOLARA_PIP_AC_PIP_WINDOW_H_

#include <memory>
#include <string>

#include "base/memory/raw_ptr.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "chrome/browser/ui/views/overlay/video_overlay_window_views.h"

class SolaraMuteButton;
class SolaraProgressBar;

namespace content {
class VideoPictureInPictureWindowController;
}

class SolaraVideoOverlayWindow : public VideoOverlayWindowViews {
 public:
  explicit SolaraVideoOverlayWindow(
      content::VideoPictureInPictureWindowController* controller);
  SolaraVideoOverlayWindow(const SolaraVideoOverlayWindow&) = delete;
  SolaraVideoOverlayWindow& operator=(const SolaraVideoOverlayWindow&) =
      delete;
  ~SolaraVideoOverlayWindow() override;

  gfx::Size GetMinimumSize() const override;
  void UpdateNaturalSize(const gfx::Size& natural_size) override;
  void ShowInactive() override;
  void Hide() override;
  void SetMediaPosition(const media_session::MediaPosition& position) override;
  void SetPlaybackState(PlaybackState playback_state) override;
  void SetMediaMuted(bool muted) override;
  void SetSourceTitle(const std::u16string& source_title) override;
  void OnNativeWidgetMove() override;
  void OnNativeWidgetDestroyed() override;
  void OnNativeWidgetSizeChanged(const gfx::Size& new_size) override;
  void OnUpdateControlsBounds() override;
  void UpdateControlsVisibility(bool is_visible, bool should_animate) override;
  gfx::Rect GetProgressViewBounds() override;

  bool Skip(bool forward);
  void SetNativeChromeEnabled(bool enabled);
  bool NativeChromeActive() const;
  bool NativeChromeHidesControls() const;
  bool NativeChromeCanPlayPause() const;
  bool NativeChromePlaying() const;
  bool NativeChromeMuted() const;
  void NativeChromeTogglePlayPause();
  void NativeChromeToggleMute();
  void NativeChromeClose();

 private:
  gfx::Rect CalculateAndUpdateWindowBounds() override;
  void SetUpViews() override;

  void OnCloseButtonPressed();
  void OnMuteButtonPressed();
  void UpdateTitle();
  void HideIdleControlsUnlessPointerOnControl();
  void MaybeSaveBounds();
  void FinishHide();

  bool native_chrome_enabled_ = false;
  bool native_chrome_was_active_ = false;
  raw_ptr<SolaraProgressBar> ac_progress_bar_ = nullptr;
  raw_ptr<SolaraMuteButton> ac_mute_button_ = nullptr;
  std::u16string ac_source_title_;
  base::TimeDelta ac_hide_fade_;
  base::OneShotTimer ac_hide_timer_;
};

SolaraVideoOverlayWindow* ShownSolaraVideoOverlayWindow();

std::unique_ptr<VideoOverlayWindowViews> NewSolaraVideoOverlayWindow(
    content::VideoPictureInPictureWindowController* controller);

#endif
