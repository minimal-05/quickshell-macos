#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <AppKit/AppKit.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <vector>
#include <string>
#include <set>

#define SOCKET_PATH "/tmp/sekaipop_privacy.socket"

@interface PrivacyBridge : NSObject
@property (nonatomic, assign) BOOL micLive;
@property (nonatomic, assign) BOOL cameraLive;
@property (nonatomic, assign) BOOL screenLive;
@property (nonatomic, strong) NSMutableArray<NSString *> *micApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *cameraApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *screenApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *audioApps;
@end

@implementation PrivacyBridge {
    int _listenFd;
    std::vector<int> _clients;
    dispatch_source_t _listenSource;
    dispatch_source_t _timerSource;
    NSString *_lastJson;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _micApps = [NSMutableArray array];
        _cameraApps = [NSMutableArray array];
        _screenApps = [NSMutableArray array];
        _audioApps = [NSMutableArray array];
        _lastJson = @"";

        [self setupSocket];
        [self startCameraMonitoring];
        [self startMicMonitoring];
        [self startScreenMonitoring];
    }
    return self;
}

- (void)setupSocket {
    unlink(SOCKET_PATH);
    _listenFd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (_listenFd < 0) return;

    int flags = fcntl(_listenFd, F_GETFL, 0);
    fcntl(_listenFd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_un un;
    un.sun_family = AF_UNIX;
    strncpy(un.sun_path, SOCKET_PATH, sizeof(un.sun_path) - 1);
    un.sun_len = (uint8_t)(2 + strlen(SOCKET_PATH) + 1);

    if (bind(_listenFd, (struct sockaddr *)&un, sizeof(un)) != 0) {
        perror("bind");
        close(_listenFd);
        _listenFd = -1;
        return;
    }

    chmod(SOCKET_PATH, 0666);
    if (listen(_listenFd, 16) != 0) {
        perror("listen");
        close(_listenFd);
        _listenFd = -1;
        return;
    }

    _listenSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, _listenFd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_listenSource, ^{
        [self acceptClient];
    });
    dispatch_resume(_listenSource);
}

- (void)acceptClient {
    int client = accept(_listenFd, NULL, NULL);
    if (client < 0) return;

    int flags = fcntl(client, F_GETFL, 0);
    fcntl(client, F_SETFL, flags | O_NONBLOCK);

    _clients.push_back(client);

    // Send current state immediately to the new client
    NSString *json = [self currentJson];
    const char *utf8 = [json UTF8String];
    write(client, utf8, strlen(utf8));
}

- (NSString *)currentJson {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"mic"] = self.micApps;
    dict[@"camera"] = self.cameraApps;
    dict[@"screen"] = self.screenApps;
    dict[@"audio"] = self.audioApps;

    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!data) return @"{}\n";
    NSMutableString *s = [[NSMutableString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [s appendString:@"\n"];
    return s;
}

- (void)broadcastState {
    NSString *json = [self currentJson];
    if ([json isEqualToString:_lastJson]) return;
    _lastJson = json;

    const char *utf8 = [json UTF8String];
    size_t len = strlen(utf8);

    for (auto it = _clients.begin(); it != _clients.end();) {
        ssize_t w = write(*it, utf8, len);
        if (w < 0 && (errno == EPIPE || errno == ECONNRESET)) {
            close(*it);
            it = _clients.erase(it);
        } else {
            ++it;
        }
    }
}

// ===== CAMERA MONITORING =====
- (void)startCameraMonitoring {
    AVCaptureDeviceDiscoverySession *session = [AVCaptureDeviceDiscoverySession
        discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal]
                              mediaType:AVMediaTypeVideo
                               position:AVCaptureDevicePositionUnspecified];
    for (AVCaptureDevice *d in session.devices) {
        [d addObserver:self forKeyPath:@"inUseByAnotherApplication" options:NSKeyValueObservingOptionNew context:nil];
    }
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(cameraConnected:)
                                                 name:AVCaptureDeviceWasConnectedNotification
                                               object:nil];
    [self updateCameraState];
}

- (void)cameraConnected:(NSNotification *)note {
    AVCaptureDevice *d = note.object;
    if ([d hasMediaType:AVMediaTypeVideo]) {
        [d addObserver:self forKeyPath:@"inUseByAnotherApplication" options:NSKeyValueObservingOptionNew context:nil];
        [self updateCameraState];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"inUseByAnotherApplication"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateCameraState];
        });
    }
}

- (void)updateCameraState {
    AVCaptureDeviceDiscoverySession *session = [AVCaptureDeviceDiscoverySession
        discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal]
                              mediaType:AVMediaTypeVideo
                               position:AVCaptureDevicePositionUnspecified];
    BOOL anyActive = NO;
    for (AVCaptureDevice *d in session.devices) {
        if ([d isInUseByAnotherApplication]) {
            anyActive = YES;
            break;
        }
    }

    self.cameraLive = anyActive;
    [self.cameraApps removeAllObjects];
    if (anyActive) {
        // Query active frontmost video app or known camera apps
        NSString *activeApp = [self findActiveAppForCamera];
        [self.cameraApps addObject:activeApp ?: @"Camera"];
    }
    [self broadcastState];
}

// ===== MICROPHONE MONITORING =====
static OSStatus audioInputListener(AudioObjectID inObjectID, UInt32 inNumberAddresses,
                                  const AudioObjectPropertyAddress inAddresses[], void *inClientData) {
    PrivacyBridge *bridge = (__bridge PrivacyBridge *)inClientData;
    dispatch_async(dispatch_get_main_queue(), ^{
        [bridge updateMicState:inObjectID];
    });
    return noErr;
}

- (void)startMicMonitoring {
    AudioObjectPropertyAddress addr = {
        .mSelector = kAudioHardwarePropertyDefaultInputDevice,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    AudioDeviceID dev = 0;
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &dev) == noErr && dev != 0) {
        AudioObjectPropertyAddress runAddr = {
            .mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListener(dev, &runAddr, audioInputListener, (__bridge void *)self);
        [self updateMicState:dev];
    }
}

- (void)updateMicState:(AudioObjectID)dev {
    UInt32 isRunning = 0;
    UInt32 size = sizeof(isRunning);
    AudioObjectPropertyAddress runAddr = {
        .mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(dev, &runAddr, 0, NULL, &size, &isRunning);

    self.micLive = (isRunning != 0);
    [self.micApps removeAllObjects];
    if (self.micLive) {
        NSString *app = [self findActiveAppForMic];
        [self.micApps addObject:app ?: @"Microphone"];
    }
    [self broadcastState];
}

// ===== SCREEN RECORDING MONITORING =====
- (void)startScreenMonitoring {
    _timerSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_timerSource, dispatch_time(DISPATCH_TIME_NOW, 0), 500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_timerSource, ^{
        [self checkScreenAndAudioState];
    });
    dispatch_resume(_timerSource);
}

- (void)checkScreenAndAudioState {
    // Check if replayd or ScreenCapture processes are recording
    BOOL screenActive = NO;
    NSMutableArray *screenNames = [NSMutableArray array];

    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        NSString *name = [app localizedName];
        NSString *bid = [app bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.screencapture"] ||
            [bid isEqualToString:@"com.apple.QuickTimePlayerX"] ||
            [bid isEqualToString:@"com.obsproject.obs-studio"] ||
            [name containsString:@"Screen Recorder"] ||
            [bid containsString:@"screencast"]) {
            // Check if active
            screenActive = YES;
            if (name && ![screenNames containsObject:name]) [screenNames addObject:name];
        }
    }

    if (screenActive != self.screenLive || ![screenNames isEqualToArray:self.screenApps]) {
        self.screenLive = screenActive;
        self.screenApps = screenNames;
        [self broadcastState];
    }
}

// Helper: resolve active app
- (NSString *)findActiveAppForCamera {
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        NSString *bid = [app bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.FaceTime"] ||
            [bid isEqualToString:@"com.apple.PhotoBooth"] ||
            [bid isEqualToString:@"us.zoom.xos"] ||
            [bid isEqualToString:@"com.microsoft.teams2"] ||
            [bid isEqualToString:@"com.google.Chrome"] ||
            [bid isEqualToString:@"org.mozilla.firefox"]) {
            if ([app isActive] || ![app isHidden]) {
                return [app localizedName];
            }
        }
    }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return [front localizedName] ?: @"Camera";
}

- (NSString *)findActiveAppForMic {
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        NSString *bid = [app bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.FaceTime"] ||
            [bid isEqualToString:@"com.hnc.Discord"] ||
            [bid isEqualToString:@"us.zoom.xos"] ||
            [bid isEqualToString:@"com.google.Chrome"] ||
            [bid isEqualToString:@"org.mozilla.firefox"] ||
            [bid isEqualToString:@"com.apple.QuickTimePlayerX"]) {
            return [app localizedName];
        }
    }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return [front localizedName] ?: @"Microphone";
}

- (void)dealloc {
    if (_listenFd >= 0) close(_listenFd);
    for (int fd : _clients) close(fd);
    unlink(SOCKET_PATH);
    [super dealloc];
}

@end

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        PrivacyBridge *bridge = [[PrivacyBridge alloc] init];
        NSLog(@"[sekaipop-privacy] Listening on %s", SOCKET_PATH);
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
