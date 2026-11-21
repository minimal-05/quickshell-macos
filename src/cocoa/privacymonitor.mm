#include "privacymonitor.hpp"

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <AppKit/AppKit.h>

#include <qjsondocument.h>
#include <qjsonobject.h>
#include <qjsonarray.h>
#include <qlocalsocket.h>
#include <qtimer.h>
#include <vector>

namespace qs::cocoa {
class PrivacyPrivate;
}

@interface QsPrivacyObserver : NSObject
@property (nonatomic, assign) qs::cocoa::PrivacyPrivate* parentPrivate;
@end

namespace qs::cocoa {

static const char* SOCKET_PATH = "/tmp/sekaipop_privacy.socket";

class PrivacyPrivate {
public:
	Privacy* q;
	QLocalSocket* socket = nullptr;
	QTimer* reconnectTimer = nullptr;
	QTimer* pollTimer = nullptr;

	bool micLive = false;
	bool cameraLive = false;
	bool screenLive = false;
	bool audioLive = false;

	QStringList micApps;
	QStringList cameraApps;
	QStringList screenApps;
	QStringList audioApps;

	QsPrivacyObserver* observer = nil;
	std::vector<AudioDeviceID> monitoredAudioDevices;

	void setupSocket() {
		socket = new QLocalSocket(q);
		reconnectTimer = new QTimer(q);
		reconnectTimer->setInterval(2000);

		QObject::connect(socket, &QLocalSocket::readyRead, q, [this] {
			while (socket->canReadLine()) {
				QByteArray line = socket->readLine().trimmed();
				if (!line.isEmpty()) {
					parseJson(line);
				}
			}
		});

		QObject::connect(socket, &QLocalSocket::connected, q, [this] {
			reconnectTimer->stop();
		});

		QObject::connect(socket, &QLocalSocket::errorOccurred, q, [this](QLocalSocket::LocalSocketError) {
			if (!reconnectTimer->isActive()) {
				reconnectTimer->start();
			}
		});

		QObject::connect(reconnectTimer, &QTimer::timeout, q, [this] {
			if (socket->state() == QLocalSocket::UnconnectedState) {
				socket->connectToServer(QString::fromUtf8(SOCKET_PATH));
			}
		});

		socket->connectToServer(QString::fromUtf8(SOCKET_PATH));
	}

	void parseJson(const QByteArray& line) {
		QJsonDocument doc = QJsonDocument::fromJson(line);
		if (!doc.isObject()) return;
		QJsonObject obj = doc.object();

		bool changed = false;

		auto parseList = [](const QJsonValue& val) -> QStringList {
			QStringList list;
			if (val.isArray()) {
				for (const auto& item : val.toArray()) {
					if (item.isString()) list.append(item.toString());
				}
			}
			return list;
		};

		if (obj.contains("mic")) {
			QStringList m = parseList(obj["mic"]);
			bool ml = !m.isEmpty();
			if (ml != micLive || m != micApps) {
				micLive = ml;
				micApps = m;
				changed = true;
			}
		}

		if (obj.contains("camera")) {
			QStringList c = parseList(obj["camera"]);
			bool cl = !c.isEmpty();
			if (cl != cameraLive || c != cameraApps) {
				cameraLive = cl;
				cameraApps = c;
				changed = true;
			}
		}

		if (obj.contains("screen")) {
			QStringList s = parseList(obj["screen"]);
			bool sl = !s.isEmpty();
			if (sl != screenLive || s != screenApps) {
				screenLive = sl;
				screenApps = s;
				changed = true;
			}
		}

		if (obj.contains("audio")) {
			QStringList a = parseList(obj["audio"]);
			bool al = !a.isEmpty();
			if (al != audioLive || a != audioApps) {
				audioLive = al;
				audioApps = a;
				changed = true;
			}
		}

		if (changed) {
			emit q->privacyChanged();
		}
	}

	QStringList resolveActiveMicApps() {
		// Identify running apps likely using the microphone
		for (NSRunningApplication* app in [[NSWorkspace sharedWorkspace] runningApplications]) {
			NSString* bid = [app bundleIdentifier];
			if ([bid isEqualToString:@"com.apple.Safari"] ||
			    [bid isEqualToString:@"com.apple.FaceTime"] ||
			    [bid isEqualToString:@"com.hnc.Discord"] ||
			    [bid isEqualToString:@"us.zoom.xos"] ||
			    [bid isEqualToString:@"com.google.Chrome"] ||
			    [bid isEqualToString:@"org.mozilla.firefox"] ||
			    [bid isEqualToString:@"com.apple.QuickTimePlayerX"]) {
				return QStringList{QString::fromNSString(app.localizedName)};
			}
		}
		NSRunningApplication* front = [[NSWorkspace sharedWorkspace] frontmostApplication];
		if (front && front.localizedName) {
			return QStringList{QString::fromNSString(front.localizedName)};
		}
		return QStringList{"Microphone"};
	}

	void checkCameraDevices() {
		if (socket && socket->state() == QLocalSocket::ConnectedState) return;

		AVCaptureDeviceDiscoverySession* session = [AVCaptureDeviceDiscoverySession
		    discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal]
		                          mediaType:AVMediaTypeVideo
		                           position:AVCaptureDevicePositionUnspecified];
		bool anyInUse = false;
		QStringList activeCams;
		for (AVCaptureDevice* d in session.devices) {
			if ([d isInUseByAnotherApplication]) {
				anyInUse = true;
				activeCams.append(QString::fromNSString(d.localizedName));
			}
		}

		if (anyInUse != cameraLive || activeCams != cameraApps) {
			cameraLive = anyInUse;
			cameraApps = activeCams;
			emit q->privacyChanged();
		}
	}

	void checkAudioDevices() {
		if (socket && socket->state() == QLocalSocket::ConnectedState) return;

		AudioObjectPropertyAddress devsAddr = {
			.mSelector = kAudioHardwarePropertyDevices,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		UInt32 size = 0;
		if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size) != noErr || size == 0) return;

		int count = size / sizeof(AudioDeviceID);
		std::vector<AudioDeviceID> allDevs(count);
		if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size, allDevs.data()) != noErr) return;

		bool anyRunning = false;
		for (AudioDeviceID dev : allDevs) {
			AudioObjectPropertyAddress streamAddr = {
				.mSelector = kAudioDevicePropertyStreams,
				.mScope = kAudioObjectPropertyScopeInput,
				.mElement = kAudioObjectPropertyElementMain
			};
			UInt32 streamSize = 0;
			AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, NULL, &streamSize);
			if (streamSize == 0) continue; // Output only device

			UInt32 isRunning = 0;
			UInt32 runSize = sizeof(isRunning);
			AudioObjectPropertyAddress runAddr = {
				.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
				.mScope = kAudioObjectPropertyScopeGlobal,
				.mElement = kAudioObjectPropertyElementMain
			};
			if (AudioObjectGetPropertyData(dev, &runAddr, 0, NULL, &runSize, &isRunning) == noErr && isRunning != 0) {
				anyRunning = true;
				break;
			}
		}

		if (anyRunning != micLive) {
			micLive = anyRunning;
			if (anyRunning) {
				micApps = resolveActiveMicApps();
				if (micApps.isEmpty()) micApps = QStringList{"Microphone"};
			} else {
				micApps.clear();
			}
			emit q->privacyChanged();
		}
	}

	void setupInProcessFallback() {
		observer = [[QsPrivacyObserver alloc] init];
		observer.parentPrivate = this;

		// 1. Camera observers
		AVCaptureDeviceDiscoverySession* session = [AVCaptureDeviceDiscoverySession
		    discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal]
		                          mediaType:AVMediaTypeVideo
		                           position:AVCaptureDevicePositionUnspecified];
		for (AVCaptureDevice* d in session.devices) {
			[d addObserver:observer forKeyPath:@"inUseByAnotherApplication" options:NSKeyValueObservingOptionNew context:nil];
		}

		[[NSNotificationCenter defaultCenter] addObserver:observer
		                                         selector:@selector(cameraConnected:)
		                                             name:AVCaptureDeviceWasConnectedNotification
		                                           object:nil];

		// 2. Microphone observers for all input devices
		AudioObjectPropertyAddress devsAddr = {
			.mSelector = kAudioHardwarePropertyDevices,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		UInt32 size = 0;
		if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size) == noErr && size > 0) {
			int count = size / sizeof(AudioDeviceID);
			std::vector<AudioDeviceID> allDevs(count);
			if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size, allDevs.data()) == noErr) {
				for (AudioDeviceID dev : allDevs) {
					AudioObjectPropertyAddress streamAddr = {
						.mSelector = kAudioDevicePropertyStreams,
						.mScope = kAudioObjectPropertyScopeInput,
						.mElement = kAudioObjectPropertyElementMain
					};
					UInt32 streamSize = 0;
					AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, NULL, &streamSize);
					if (streamSize == 0) continue;

					AudioObjectPropertyAddress runAddr = {
						.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
						.mScope = kAudioObjectPropertyScopeGlobal,
						.mElement = kAudioObjectPropertyElementMain
					};
					AudioObjectAddPropertyListener(dev, &runAddr, fallbackAudioListener, this);
					monitoredAudioDevices.push_back(dev);
				}
			}
		}

		// Immediate check on startup
		checkCameraDevices();
		checkAudioDevices();

		// Safety net polling timer (500 ms)
		pollTimer = new QTimer(q);
		pollTimer->setInterval(500);
		QObject::connect(pollTimer, &QTimer::timeout, q, [this] {
			checkCameraDevices();
			checkAudioDevices();
		});
		pollTimer->start();
	}

	void tearDownInProcessFallback() {
		if (pollTimer) {
			pollTimer->stop();
			pollTimer = nullptr;
		}

		AudioObjectPropertyAddress runAddr = {
			.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		for (AudioDeviceID dev : monitoredAudioDevices) {
			AudioObjectRemovePropertyListener(dev, &runAddr, fallbackAudioListener, this);
		}
		monitoredAudioDevices.clear();

		if (observer != nil) {
			[[NSNotificationCenter defaultCenter] removeObserver:observer];
			observer = nil;
		}
	}

	static OSStatus fallbackAudioListener(AudioObjectID, UInt32, const AudioObjectPropertyAddress*, void* ctx) {
		auto* self = static_cast<PrivacyPrivate*>(ctx);
		dispatch_async(dispatch_get_main_queue(), [self] {
			self->checkAudioDevices();
		});
		return noErr;
	}
};

} // namespace qs::cocoa

@implementation QsPrivacyObserver

- (void)cameraConnected:(NSNotification *)note {
    AVCaptureDevice *d = note.object;
    if ([d hasMediaType:AVMediaTypeVideo]) {
        [d addObserver:self forKeyPath:@"inUseByAnotherApplication" options:NSKeyValueObservingOptionNew context:nil];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"inUseByAnotherApplication"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            auto *priv = self.parentPrivate;
            if (priv) priv->checkCameraDevices();
        });
    }
}

@end

namespace qs::cocoa {

Privacy::Privacy(QObject* parent)
    : QObject(parent), d(new PrivacyPrivate) {
	d->q = this;
	d->setupSocket();
	d->setupInProcessFallback();
}

Privacy::~Privacy() {
	d->tearDownInProcessFallback();
	delete d;
}

bool Privacy::micLive() const { return d->micLive; }
bool Privacy::cameraLive() const { return d->cameraLive; }
bool Privacy::screenLive() const { return d->screenLive; }
bool Privacy::audioLive() const { return d->audioLive; }
bool Privacy::active() const { return d->micLive || d->cameraLive || d->screenLive || d->audioLive; }

QStringList Privacy::micApps() const { return d->micApps; }
QStringList Privacy::cameraApps() const { return d->cameraApps; }
QStringList Privacy::screenApps() const { return d->screenApps; }
QStringList Privacy::audioApps() const { return d->audioApps; }

QString Privacy::summary() const {
	QStringList all;
	all.append(d->cameraApps);
	all.append(d->micApps);
	all.append(d->screenApps);
	all.append(d->audioApps);
	all.removeDuplicates();

	if (all.isEmpty()) return QString();
	if (all.size() == 1) return all.first();
	return QString("%1 +%2").arg(all.first()).arg(all.size() - 1);
}

} // namespace qs::cocoa
