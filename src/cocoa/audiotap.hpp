#pragma once

#include <qlist.h>
#include <qobject.h>
#include <qqmlintegration.h>
#include <qtmetamacros.h>
#include <qvariant.h>

#include <memory>

namespace qs::cocoa {

/// In-process macOS system audio capture + FFT / note analyzer for SekaiPop's
/// visualizer widgets and bar media pill.
///
/// Uses CoreAudio's Process Tap API (AudioHardwareCreateProcessTap, macOS 14.2+)
/// with a private unmuted global tap, so no virtual audio driver (e.g. BlackHole)
/// or Screen Recording permission is required. Requires
/// NSAudioCaptureUsageDescription in Quickshell.app's Info.plist.
///
/// Demand-counted across two tiers so idle/paused/locked states cost zero CPU:
///   - demandBands50(+1/-1): 50 log-spaced bands (0..1000) for PcCavaService / shader styles
///   - demandBands24(+1/-1): 24 log-spaced bands (0..1000) for fallback Sekai mode
///   - demandAnalyzer(+1/-1): full 60 fps note analyzer frames (b, o, e, v)
class AudioTap: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(AudioTap);
	QML_SINGLETON;
	// clang-format off
	Q_PROPERTY(bool supported READ supported CONSTANT);
	Q_PROPERTY(bool active READ active NOTIFY activeChanged);
	Q_PROPERTY(bool permissionDenied READ permissionDenied NOTIFY permissionDeniedChanged);
	Q_PROPERTY(QList<double> bands50 READ bands50 NOTIFY bands50Changed);
	Q_PROPERTY(QList<double> bands24 READ bands24 NOTIFY bands24Changed);
	// clang-format on

public:
	explicit AudioTap(QObject* parent = nullptr);
	~AudioTap() override;
	Q_DISABLE_COPY_MOVE(AudioTap);

	[[nodiscard]] bool supported() const;
	[[nodiscard]] bool active() const;
	[[nodiscard]] bool permissionDenied() const;
	[[nodiscard]] QList<double> bands50() const;
	[[nodiscard]] QList<double> bands24() const;

	Q_INVOKABLE void demandBands50(int delta);
	Q_INVOKABLE void demandBands24(int delta);
	Q_INVOKABLE void demandAnalyzer(int delta);

signals:
	void activeChanged();
	void permissionDeniedChanged();
	void bands50Changed();
	void bands24Changed();
	void analyzerFrame(const QVariantMap& frame);

private:
	struct Impl;
	std::unique_ptr<Impl> d;
};

} // namespace qs::cocoa
