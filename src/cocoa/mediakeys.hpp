#pragma once

#include <qobject.h>
#include <qqmlintegration.h>
#include <qtmetamacros.h>

namespace qs::cocoa {

/// Intercepts hardware media keys (volume, brightness, media) using a CGEventTap.
///
/// Requires Accessibility permission. When active, matching events are swallowed
/// (preventing macOS from showing its native HUD/bezel) and emitted as Qt signals
/// directly into Quickshell.
class MediaKeys: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(MediaKeys);
	QML_SINGLETON;

	Q_PROPERTY(bool enabled READ enabled WRITE setEnabled NOTIFY enabledChanged);
	Q_PROPERTY(bool interceptVolume READ interceptVolume WRITE setInterceptVolume NOTIFY interceptVolumeChanged);
	Q_PROPERTY(bool interceptBrightness READ interceptBrightness WRITE setInterceptBrightness NOTIFY interceptBrightnessChanged);
	Q_PROPERTY(bool interceptMedia READ interceptMedia WRITE setInterceptMedia NOTIFY interceptMediaChanged);
	Q_PROPERTY(bool trusted READ trusted NOTIFY trustedChanged);

public:
	explicit MediaKeys(QObject* parent = nullptr);
	~MediaKeys() override;
	Q_DISABLE_COPY_MOVE(MediaKeys);

	[[nodiscard]] bool enabled() const { return this->mEnabled; }
	[[nodiscard]] bool interceptVolume() const { return this->mInterceptVolume; }
	[[nodiscard]] bool interceptBrightness() const { return this->mInterceptBrightness; }
	[[nodiscard]] bool interceptMedia() const { return this->mInterceptMedia; }
	[[nodiscard]] bool trusted() const;

	void setEnabled(bool enabled);
	void setInterceptVolume(bool intercept);
	void setInterceptBrightness(bool intercept);
	void setInterceptMedia(bool intercept);

	// Internal callback dispatch
	Q_INVOKABLE bool handleMediaKey(int keyCode, int keyState, bool repeat = false);
	void startTap();
	void stopTap();

signals:
	void enabledChanged();
	void interceptVolumeChanged();
	void interceptBrightnessChanged();
	void interceptMediaChanged();
	void trustedChanged();

	void volumeUp();
	void volumeDown();
	void mute();
	void brightnessUp();
	void brightnessDown();
	void playPause();
	void nextTrack();
	void previousTrack();

private:
	bool mEnabled = true;
	bool mInterceptVolume = true;
	bool mInterceptBrightness = true;
	bool mInterceptMedia = false;

	void* mTapMachPort = nullptr;
	void* mRunLoopSource = nullptr;
};

} // namespace qs::cocoa
