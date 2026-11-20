#pragma once

#include <qlist.h>
#include <qobject.h>
#include <qqmlintegration.h>
#include <qstring.h>
#include <qtmetamacros.h>
#include <qtypes.h>
#include <qvariant.h>

namespace qs::cocoa {

/// macOS display color profile control using ColorSync.
class ColorProfile: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(ColorProfile);
	QML_SINGLETON;

	Q_PROPERTY(bool supported READ supported CONSTANT);
	Q_PROPERTY(QString activeProfile READ activeProfile NOTIFY profileChanged);
	Q_PROPERTY(QString activeProfileUrl READ activeProfileUrl NOTIFY profileChanged);
	Q_PROPERTY(bool isWideGamut READ isWideGamut NOTIFY profileChanged);
	Q_PROPERTY(QVariantList availableProfiles READ availableProfiles NOTIFY profileChanged);
	Q_PROPERTY(QVariantList displays READ displays NOTIFY displaysChanged);

public:
	explicit ColorProfile(QObject* parent = nullptr);
	~ColorProfile() override;
	Q_DISABLE_COPY_MOVE(ColorProfile);

	[[nodiscard]] bool supported() const { return this->mSupported; }
	[[nodiscard]] QString activeProfile() const { return this->mActiveProfile; }
	[[nodiscard]] QString activeProfileUrl() const { return this->mActiveProfileUrl; }
	[[nodiscard]] bool isWideGamut() const { return this->mIsWideGamut; }
	[[nodiscard]] QVariantList availableProfiles() const { return this->mAvailableProfiles; }
	[[nodiscard]] QVariantList displays() const { return this->mDisplays; }

	Q_INVOKABLE bool setProfile(const QString& nameOrUrl, quint32 displayId = 0);
	Q_INVOKABLE bool resetProfile(quint32 displayId = 0);
	Q_INVOKABLE void refresh();

signals:
	void profileChanged();
	void displaysChanged();

private:
	void poll();
	void scanProfiles();

	bool mSupported = false;
	QString mActiveProfile;
	QString mActiveProfileUrl;
	bool mIsWideGamut = false;
	QVariantList mAvailableProfiles;
	QVariantList mDisplays;
	void* mObserver = nullptr;
};

} // namespace qs::cocoa
