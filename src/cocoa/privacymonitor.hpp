#pragma once

#include <qobject.h>
#include <qqmlintegration.h>
#include <qstring.h>
#include <qstringlist.h>
#include <qtmetamacros.h>

namespace qs::cocoa {

class PrivacyPrivate;

/// Exposes real-time microphone, camera, desktop audio, and screen capture
/// status on macOS, with active application names.
class Privacy: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(Privacy);
	QML_SINGLETON;

	Q_PROPERTY(bool micLive READ micLive NOTIFY privacyChanged);
	Q_PROPERTY(bool cameraLive READ cameraLive NOTIFY privacyChanged);
	Q_PROPERTY(bool screenLive READ screenLive NOTIFY privacyChanged);
	Q_PROPERTY(bool audioLive READ audioLive NOTIFY privacyChanged);
	Q_PROPERTY(bool active READ active NOTIFY privacyChanged);

	Q_PROPERTY(QStringList micApps READ micApps NOTIFY privacyChanged);
	Q_PROPERTY(QStringList cameraApps READ cameraApps NOTIFY privacyChanged);
	Q_PROPERTY(QStringList screenApps READ screenApps NOTIFY privacyChanged);
	Q_PROPERTY(QStringList audioApps READ audioApps NOTIFY privacyChanged);

	Q_PROPERTY(QString summary READ summary NOTIFY privacyChanged);
	Q_PROPERTY(bool nativeSuppressed READ nativeSuppressed WRITE setNativeSuppressed NOTIFY nativeSuppressedChanged);

public:
	explicit Privacy(QObject* parent = nullptr);
	~Privacy() override;
	Q_DISABLE_COPY_MOVE(Privacy);

	[[nodiscard]] bool micLive() const;
	[[nodiscard]] bool cameraLive() const;
	[[nodiscard]] bool screenLive() const;
	[[nodiscard]] bool audioLive() const;
	[[nodiscard]] bool active() const;
	[[nodiscard]] bool nativeSuppressed() const;

	Q_INVOKABLE void setNativeSuppressed(bool suppressed);

	[[nodiscard]] QStringList micApps() const;
	[[nodiscard]] QStringList cameraApps() const;
	[[nodiscard]] QStringList screenApps() const;
	[[nodiscard]] QStringList audioApps() const;

	[[nodiscard]] QString summary() const;

signals:
	void privacyChanged();
	void nativeSuppressedChanged();

private:
	PrivacyPrivate* d;
};

} // namespace qs::cocoa
