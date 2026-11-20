#pragma once

#include <qobject.h>
#include <qqmlintegration.h>
#include <qtmetamacros.h>

namespace qs::cocoa {

/// macOS native session lock and sleep watcher, providing hardware-backed lock integration.
class SessionLock: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(SessionLock);
	QML_SINGLETON;

	Q_PROPERTY(bool isLocked READ isLocked NOTIFY isLockedChanged);
	Q_PROPERTY(bool isSleeping READ isSleeping NOTIFY isSleepingChanged);
	Q_PROPERTY(bool isSecure READ isSecure CONSTANT);

public:
	explicit SessionLock(QObject* parent = nullptr);
	~SessionLock() override;
	Q_DISABLE_COPY_MOVE(SessionLock);

	[[nodiscard]] bool isLocked() const { return this->mIsLocked; }
	[[nodiscard]] bool isSleeping() const { return this->mIsSleeping; }
	[[nodiscard]] bool isSecure() const { return true; }

	Q_INVOKABLE void lock();
	Q_INVOKABLE void sleepDisplay();
	Q_INVOKABLE void suspend();

signals:
	void isLockedChanged();
	void isSleepingChanged();
	void screenLocked();
	void screenUnlocked();
	void displaySleeping();
	void displayWoke();
	void systemWillSleep();
	void systemDidWake();

private:
	void pollInitialState();

	bool mIsLocked = false;
	bool mIsSleeping = false;

	void* mDistLockObserver = nullptr;
	void* mDistUnlockObserver = nullptr;
	void* mScreenSleepObserver = nullptr;
	void* mScreenWakeObserver = nullptr;
	void* mSysSleepObserver = nullptr;
	void* mSysWakeObserver = nullptr;
};

} // namespace qs::cocoa
