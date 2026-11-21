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

	bool micLive = false;
	bool cameraLive = false;
	bool screenLive = false;
	bool audioLive = false;

	QStringList micApps;
	QStringList cameraApps;
	QStringList screenApps;
	QStringList audioApps;

	QsPrivacyObserver* observer = nil;
	AudioDeviceID micDeviceId = 0;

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

	// In-process fallback when the daemon is not running
	void setupInProcessFallback() {
		observer = [[QsPrivacyObserver alloc] init];
		observer.parentPrivate = this;

		// 1. Camera fallback via AVCaptureDevice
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

		// 2. Microphone fallback via CoreAudio
		AudioObjectPropertyAddress addr = {
			.mSelector = kAudioHardwarePropertyDefaultInputDevice,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		UInt32 size = sizeof(micDeviceId);
		if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &micDeviceId) == noErr && micDeviceId != 0) {
			AudioObjectPropertyAddress runAddr = {
				.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
				.mScope = kAudioObjectPropertyScopeGlobal,
				.mElement = kAudioObjectPropertyElementMain
			};
			AudioObjectAddPropertyListener(micDeviceId, &runAddr, fallbackAudioListener, this);
		}
	}

	void tearDownInProcessFallback() {
		if (micDeviceId != 0) {
			AudioObjectPropertyAddress runAddr = {
				.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
				.mScope = kAudioObjectPropertyScopeGlobal,
				.mElement = kAudioObjectPropertyElementMain
			};
			AudioObjectRemovePropertyListener(micDeviceId, &runAddr, fallbackAudioListener, this);
		}
		if (observer != nil) {
			[[NSNotificationCenter defaultCenter] removeObserver:observer];
			observer = nil;
		}
	}

	static OSStatus fallbackAudioListener(AudioObjectID id, UInt32, const AudioObjectPropertyAddress*, void* ctx) {
		auto* self = static_cast<PrivacyPrivate*>(ctx);
		UInt32 isRunning = 0;
		UInt32 size = sizeof(isRunning);
		AudioObjectPropertyAddress runAddr = {
			.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		AudioObjectGetPropertyData(id, &runAddr, 0, NULL, &size, &isRunning);

		dispatch_async(dispatch_get_main_queue(), [self, isRunning] {
			if (self->socket && self->socket->state() == QLocalSocket::ConnectedState) return;

			bool ml = (isRunning != 0);
			if (ml != self->micLive) {
				self->micLive = ml;
				if (ml && self->micApps.isEmpty()) self->micApps = QStringList{"Microphone"};
				else if (!ml) self->micApps.clear();
				emit self->q->privacyChanged();
			}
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
        AVCaptureDevice *d = (AVCaptureDevice *)object;
        BOOL inUse = [d isInUseByAnotherApplication];
        dispatch_async(dispatch_get_main_queue(), ^{
            auto *priv = self.parentPrivate;
            if (!priv) return;
            if (priv->socket && priv->socket->state() == QLocalSocket::ConnectedState) return;

            if (inUse != priv->cameraLive) {
                priv->cameraLive = inUse;
                if (inUse && priv->cameraApps.isEmpty()) priv->cameraApps = QStringList{QString::fromNSString(d.localizedName)};
                else if (!inUse) priv->cameraApps.clear();
                emit priv->q->privacyChanged();
            }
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
