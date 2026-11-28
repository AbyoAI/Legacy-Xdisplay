// XDisplay Lite - iPad side. Deployment target iOS 9.0, ARC, UIKit only, single file.
//
// The app listens on a TCP port. The PC reaches it through the USB cable (usbmuxd),
// streams JPEG frames, and receives touch / mouse / keyboard / media-key events.
// Wire protocol: see host/src/proto.rs.
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

#define LISTEN_PORT        7788
#define BIND_LOOPBACK_ONLY 0   // 1 = only accept connections tunnelled over USB (harder to reach over Wi-Fi)
#define USE_NATIVE_PIXELS  0   // 1 = ask for retina-sized frames (sharper, heavier on both sides)

enum { T_HELLO = 1, T_FRAME = 2, T_TOUCH = 3, T_CONFIG = 4, T_MOUSE = 5, T_KEY = 6, T_TEXT = 7, T_MEDIA = 8 };
static const uint8_t kProtoVersion = 1;

// Windows virtual-key codes we use.
enum {
    XVK_BACK = 0x08, XVK_TAB = 0x09, XVK_RETURN = 0x0D, XVK_SHIFT = 0x10, XVK_CONTROL = 0x11, XVK_MENU = 0x12,
    XVK_CAPITAL = 0x14, XVK_ESCAPE = 0x1B, XVK_SPACE = 0x20, XVK_PRIOR = 0x21, XVK_NEXT = 0x22, XVK_END = 0x23,
    XVK_HOME = 0x24, XVK_LEFT = 0x25, XVK_UP = 0x26, XVK_RIGHT = 0x27, XVK_DOWN = 0x28, XVK_SNAPSHOT = 0x2C,
    XVK_INSERT = 0x2D, XVK_DELETE = 0x2E, XVK_LWIN = 0x5B, XVK_F1 = 0x70,
    XVK_OEM_1 = 0xBA, XVK_PLUS = 0xBB, XVK_COMMA = 0xBC, XVK_MINUS = 0xBD, XVK_PERIOD = 0xBE, XVK_OEM_2 = 0xBF,
    XVK_OEM_3 = 0xC0, XVK_OEM_4 = 0xDB, XVK_OEM_5 = 0xDC, XVK_OEM_6 = 0xDD, XVK_OEM_7 = 0xDE,
    XVK_VOL_MUTE = 0xAD, XVK_VOL_DOWN = 0xAE, XVK_VOL_UP = 0xAF, XVK_NEXT_TRACK = 0xB0, XVK_PREV_TRACK = 0xB1,
    XVK_STOP = 0xB2, XVK_PLAY_PAUSE = 0xB3
};

#pragma mark - Settings

@interface XDSettings : NSObject
@property (nonatomic) int quality, fps, scale, autoBlank, mouseMode;   // autoBlank = minutes (0 = off)
@property (nonatomic) float brightness, sensitivity;
@property (nonatomic) BOOL powerSave, naturalScroll;
+ (instancetype)shared;
- (void)save;
// Values actually used (power save clamps them).
- (int)effQuality;
- (int)effFps;
- (int)effScale;
- (float)effBrightness;
@end

@implementation XDSettings
+ (instancetype)shared {
    static XDSettings *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[XDSettings alloc] init]; [s load]; });
    return s;
}
- (void)load {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d registerDefaults:@{ @"quality": @70, @"fps": @30, @"scale": @100, @"autoBlank": @0, @"mouseMode": @0,
                           @"brightness": @([UIScreen mainScreen].brightness), @"sensitivity": @1.2f,
                           @"powerSave": @NO, @"naturalScroll": @YES }];
    _quality = (int)[d integerForKey:@"quality"];
    _fps = (int)[d integerForKey:@"fps"];
    _scale = (int)[d integerForKey:@"scale"];
    _autoBlank = (int)[d integerForKey:@"autoBlank"];
    _mouseMode = (int)[d integerForKey:@"mouseMode"];
    _brightness = [d floatForKey:@"brightness"];
    _sensitivity = [d floatForKey:@"sensitivity"];
    _powerSave = [d boolForKey:@"powerSave"];
    _naturalScroll = [d boolForKey:@"naturalScroll"];
}
- (void)save {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setInteger:_quality forKey:@"quality"];
    [d setInteger:_fps forKey:@"fps"];
    [d setInteger:_scale forKey:@"scale"];
    [d setInteger:_autoBlank forKey:@"autoBlank"];
    [d setInteger:_mouseMode forKey:@"mouseMode"];
    [d setFloat:_brightness forKey:@"brightness"];
    [d setFloat:_sensitivity forKey:@"sensitivity"];
    [d setBool:_powerSave forKey:@"powerSave"];
    [d setBool:_naturalScroll forKey:@"naturalScroll"];
}
- (int)effQuality { return _powerSave ? MIN(_quality, 50) : _quality; }
- (int)effFps { return _powerSave ? MIN(_fps, 15) : _fps; }
- (int)effScale { return _powerSave ? MIN(_scale, 75) : _scale; }
- (float)effBrightness { return _powerSave ? MIN(_brightness, 0.25f) : _brightness; }
@end

#pragma mark - Network

@class XDServer;
@protocol XDServerDelegate <NSObject>
- (void)server:(XDServer *)s didDecodeFrame:(CGImageRef)img;                 // main queue
- (void)serverConnectionChanged:(XDServer *)s;                                // main queue
- (void)server:(XDServer *)s nowPlaying:(NSString *)text status:(int)status;  // main queue
@end

@interface XDServer : NSObject
@property (nonatomic, weak) id<XDServerDelegate> delegate;
@property (nonatomic, readonly) BOOL connected;
- (void)start;
- (void)sendHelloWidth:(int)w height:(int)h;
- (void)sendConfigQuality:(int)q fps:(int)fps scale:(int)scale;
- (void)sendTouch:(uint8_t)action x:(uint16_t)x y:(uint16_t)y;
- (void)sendMouse:(uint8_t)kind a:(int16_t)a b:(int16_t)b;
- (void)sendKey:(uint8_t)action vk:(uint16_t)vk flags:(uint8_t)flags;
- (void)sendText:(NSString *)text;
@end

static BOOL readFully(int fd, void *buf, size_t n) {
    uint8_t *p = (uint8_t *)buf;
    while (n > 0) {
        ssize_t r = recv(fd, p, n, 0);
        if (r > 0) { p += r; n -= (size_t)r; }
        else if (r < 0 && errno == EINTR) { continue; }
        else { return NO; }
    }
    return YES;
}

@implementation XDServer {
    int _clientFd;
    dispatch_queue_t _writeQ;
    dispatch_queue_t _decodeQ;
    NSData *_pending;      // newest undecoded frame; older ones are dropped
    BOOL _decoding;
    int _helloW, _helloH;
}

- (instancetype)init {
    if ((self = [super init])) {
        _clientFd = -1;
        _writeQ  = dispatch_queue_create("xd.write",  DISPATCH_QUEUE_SERIAL);
        _decodeQ = dispatch_queue_create("xd.decode", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)connected {
    @synchronized (self) { return _clientFd >= 0; }
}

- (void)start {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ [self acceptLoop]; });
}

- (void)acceptLoop {
    for (;;) {   // (re)create the listening socket; iOS may kill it while the app is suspended
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { sleep(1); continue; }
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        struct sockaddr_in a;
        memset(&a, 0, sizeof a);
        a.sin_len = sizeof a;
        a.sin_family = AF_INET;
        a.sin_port = htons(LISTEN_PORT);
        a.sin_addr.s_addr = BIND_LOOPBACK_ONLY ? htonl(INADDR_LOOPBACK) : htonl(INADDR_ANY);
        if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0 || listen(fd, 2) != 0) { close(fd); sleep(1); continue; }
        for (;;) {
            int c = accept(fd, NULL, NULL);
            if (c < 0) { if (errno == EINTR) continue; break; }
            [self adoptClient:c];
        }
        close(fd);
        sleep(1);
    }
}

- (void)adoptClient:(int)c {
    int one = 1;
    setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);   // never die on a broken pipe
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    int old;
    @synchronized (self) { old = _clientFd; _clientFd = c; }
    if (old >= 0) shutdown(old, SHUT_RDWR);                      // its read loop will close it
    [self notifyConnection];
    [self resendHello];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{ [self readLoop:c]; });
}

- (void)notifyConnection {
    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate serverConnectionChanged:self]; });
}

- (void)readLoop:(int)fd {
    for (;;) {
        uint8_t h[5];
        if (!readFully(fd, h, 5)) break;
        uint32_t len = ((uint32_t)h[0] << 24) | ((uint32_t)h[1] << 16) | ((uint32_t)h[2] << 8) | h[3];
        uint8_t type = h[4];
        if (len < 1 || len > 16u * 1024u * 1024u) break;
        size_t plen = len - 1;
        NSMutableData *d = [NSMutableData dataWithLength:plen];
        if (plen > 0 && !readFully(fd, d.mutableBytes, plen)) break;
        if (type == T_FRAME) {
            [self queueFrame:d];
        } else if (type == T_MEDIA && plen >= 1) {
            int status = ((const uint8_t *)d.bytes)[0];
            NSString *text = [[NSString alloc] initWithBytes:(const uint8_t *)d.bytes + 1 length:plen - 1 encoding:NSUTF8StringEncoding];
            dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate server:self nowPlaying:text ?: @"" status:status]; });
        }
    }
    close(fd);
    BOOL wasCurrent = NO;
    @synchronized (self) { if (_clientFd == fd) { _clientFd = -1; wasCurrent = YES; } }
    if (wasCurrent) [self notifyConnection];
}

#pragma mark Frames

- (void)queueFrame:(NSData *)jpeg {
    BOOL start = NO;
    @synchronized (self) {
        _pending = jpeg;
        if (!_decoding) { _decoding = YES; start = YES; }
    }
    if (!start) return;
    dispatch_async(_decodeQ, ^{
        for (;;) {
            NSData *d;
            @synchronized (self) {
                d = self->_pending;
                self->_pending = nil;
                if (!d) { self->_decoding = NO; return; }
            }
            CGImageRef img = [self newDecodedImage:d];
            if (img) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.delegate server:self didDecodeFrame:img];
                    CGImageRelease(img);
                });
            }
        }
    });
}

// Decode off the main thread so heavy desktop updates never jank the UI.
- (CGImageRef)newDecodedImage:(NSData *)d {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
    if (!src) return NULL;
    NSDictionary *opts = @{ (__bridge id)kCGImageSourceShouldCache: @YES,
                            (__bridge id)kCGImageSourceShouldCacheImmediately: @YES };
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    return img;   // +1
}

#pragma mark Outgoing

- (void)sendType:(uint8_t)t payload:(NSData *)p {
    int fd;
    @synchronized (self) { fd = _clientFd; }
    if (fd < 0 || p.length > 4096) return;
    NSMutableData *m = [NSMutableData dataWithCapacity:5 + p.length];
    uint32_t len = (uint32_t)p.length + 1;
    uint8_t hdr[5] = { (uint8_t)(len >> 24), (uint8_t)(len >> 16), (uint8_t)(len >> 8), (uint8_t)len, t };
    [m appendBytes:hdr length:5];
    [m appendData:p];
    dispatch_async(_writeQ, ^{ send(fd, m.bytes, m.length, 0); });
}

- (void)sendBytes:(const uint8_t *)b length:(NSUInteger)n type:(uint8_t)t {
    [self sendType:t payload:[NSData dataWithBytes:b length:n]];
}

- (void)sendHelloWidth:(int)w height:(int)h {
    @synchronized (self) { _helloW = w; _helloH = h; }
    [self resendHello];
}

- (void)resendHello {
    int w, h;
    @synchronized (self) { w = _helloW; h = _helloH; }
    if (w <= 0 || h <= 0) return;
    uint8_t p[5] = { kProtoVersion, (uint8_t)(w >> 8), (uint8_t)w, (uint8_t)(h >> 8), (uint8_t)h };
    [self sendBytes:p length:5 type:T_HELLO];
}

- (void)sendConfigQuality:(int)q fps:(int)fps scale:(int)scale {
    uint8_t p[3] = { (uint8_t)q, (uint8_t)fps, (uint8_t)scale };
    [self sendBytes:p length:3 type:T_CONFIG];
}

- (void)sendTouch:(uint8_t)action x:(uint16_t)x y:(uint16_t)y {
    uint8_t p[5] = { action, (uint8_t)(x >> 8), (uint8_t)x, (uint8_t)(y >> 8), (uint8_t)y };
    [self sendBytes:p length:5 type:T_TOUCH];
}

- (void)sendMouse:(uint8_t)kind a:(int16_t)a b:(int16_t)b {
    uint16_t ua = (uint16_t)a, ub = (uint16_t)b;
    uint8_t p[5] = { kind, (uint8_t)(ua >> 8), (uint8_t)ua, (uint8_t)(ub >> 8), (uint8_t)ub };
    [self sendBytes:p length:5 type:T_MOUSE];
}

- (void)sendKey:(uint8_t)action vk:(uint16_t)vk flags:(uint8_t)flags {
    uint8_t p[4] = { action, (uint8_t)(vk >> 8), (uint8_t)vk, flags };
    [self sendBytes:p length:4 type:T_KEY];
}

- (void)sendText:(NSString *)text {
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length) [self sendType:T_TEXT payload:d];
}

@end

#pragma mark - Pointer view (picture + touch/trackpad engine)

typedef void (^XDTouchHandler)(uint8_t action, uint16_t x, uint16_t y);
typedef void (^XDMouseHandler)(uint8_t kind, int16_t a, int16_t b);

@interface XDView : UIView
@property (nonatomic, strong) CALayer *content;
@property (nonatomic, assign) CGSize imageSize;
@property (nonatomic, assign) int mode;              // 0 = touch screen (absolute), 1 = trackpad (relative)
@property (nonatomic, assign) float sensitivity;
@property (nonatomic, assign) BOOL naturalScroll;
@property (nonatomic, copy) XDTouchHandler touchHandler;
@property (nonatomic, copy) XDMouseHandler mouseHandler;
@property (nonatomic, copy) void (^activityHandler)(void);
- (void)showImage:(CGImageRef)img;
- (void)resetGesture;
@end

enum { GNone = 0, GSingle = 1, GScroll = 2 };

@implementation XDView {
    int _gesture;
    UITouch *_tracking;
    CGPoint _downPoint, _lastPoint;
    NSTimeInterval _downTime, _scrollStart, _lastTapTime;
    BOOL _pendingDown, _leftDown, _moved, _dragLock, _tapValid;
    CGPoint _scrollLast, _scrollAccum, _remainder;
    CGFloat _scrollMoved;
}

- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.backgroundColor = [UIColor blackColor];
        self.multipleTouchEnabled = YES;
        self.opaque = YES;
        _sensitivity = 1.2f;
        _naturalScroll = YES;
        _content = [CALayer layer];
        _content.contentsGravity = kCAGravityResizeAspect;
        _content.magnificationFilter = kCAFilterLinear;
        _content.minificationFilter = kCAFilterLinear;
        [self.layer addSublayer:_content];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _content.frame = self.bounds;
    [CATransaction commit];
}

- (void)showImage:(CGImageRef)img {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];   // no cross-fade between frames
    _content.contents = (__bridge id)img;
    [CATransaction commit];
}

// Where the picture actually sits inside the view (aspect-fit).
- (CGRect)imageRect {
    CGSize b = self.bounds.size, s = self.imageSize;
    if (s.width <= 0 || s.height <= 0) return self.bounds;
    CGFloat k = MIN(b.width / s.width, b.height / s.height);
    CGSize d = CGSizeMake(s.width * k, s.height * k);
    return CGRectMake((b.width - d.width) / 2, (b.height - d.height) / 2, d.width, d.height);
}

// Returns whether the point is inside the picture; x/y are clamped to 0..1.
- (BOOL)normalizePoint:(CGPoint)p x:(CGFloat *)x y:(CGFloat *)y {
    CGRect r = [self imageRect];
    CGFloat nx = (p.x - r.origin.x) / MAX(r.size.width, 1);
    CGFloat ny = (p.y - r.origin.y) / MAX(r.size.height, 1);
    BOOL inside = nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1;
    *x = MIN(MAX(nx, 0), 1);
    *y = MIN(MAX(ny, 0), 1);
    return inside;
}

- (void)emitTouch:(uint8_t)action at:(CGPoint)p {
    CGFloat x, y;
    [self normalizePoint:p x:&x y:&y];
    if (_touchHandler) _touchHandler(action, (uint16_t)lrint(x * 65535.0), (uint16_t)lrint(y * 65535.0));
}

- (void)emitMouse:(uint8_t)kind a:(int)a b:(int)b {
    if (_mouseHandler) _mouseHandler(kind, (int16_t)a, (int16_t)b);
}

- (void)click:(int)button {
    [self emitMouse:1 a:button b:0];
    [self emitMouse:2 a:button b:0];
}

- (void)resetGesture {
    if (_leftDown && _mode == 0) [self emitTouch:2 at:_lastPoint];
    if (_dragLock) [self emitMouse:2 a:0 b:0];
    _gesture = GNone; _tracking = nil;
    _pendingDown = _leftDown = _dragLock = _moved = NO;
}

static CGPoint centroid(NSSet *touches, UIView *v) {
    CGFloat sx = 0, sy = 0; int n = 0;
    for (UITouch *t in touches) {
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) continue;
        CGPoint p = [t locationInView:v];
        sx += p.x; sy += p.y; n++;
    }
    return n ? CGPointMake(sx / n, sy / n) : CGPointZero;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_activityHandler) _activityHandler();
    NSSet *all = event.allTouches;
    if (all.count >= 2) {                         // second finger: scroll / right-click gesture
        [self resetGestureKeepingScroll];
        _gesture = GScroll;
        _scrollStart = ((UITouch *)all.anyObject).timestamp;
        _scrollLast = centroid(all, self);
        _scrollAccum = CGPointZero;
        _scrollMoved = 0;
        return;
    }
    if (_gesture != GNone) return;
    UITouch *t = touches.anyObject;
    _tracking = t;
    _downPoint = _lastPoint = [t locationInView:self];
    _downTime = t.timestamp;
    _moved = NO;
    _remainder = CGPointZero;
    if (_mode == 0) {
        CGFloat x, y;
        if (![self normalizePoint:_downPoint x:&x y:&y]) { _tracking = nil; return; }   // ignore the black bars
        _pendingDown = YES;                       // click happens on release, drag on first movement
    } else if (_tapValid && t.timestamp - _lastTapTime < 0.3) {
        _dragLock = YES;                          // tap-then-drag = hold left button
        [self emitMouse:1 a:0 b:0];
    }
    _gesture = GSingle;
}

- (void)resetGestureKeepingScroll {
    // A second finger arrived: undo any half-started single-finger action without clicking.
    if (_leftDown && _mode == 0) [self emitTouch:2 at:_lastPoint];
    if (_dragLock) [self emitMouse:2 a:0 b:0];
    _tracking = nil;
    _pendingDown = _leftDown = _dragLock = _moved = NO;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_activityHandler) _activityHandler();
    if (_gesture == GScroll) {
        CGPoint c = centroid(event.allTouches, self);
        CGFloat dx = c.x - _scrollLast.x, dy = c.y - _scrollLast.y;
        _scrollLast = c;
        _scrollMoved += fabs(dx) + fabs(dy);
        CGFloat dir = _naturalScroll ? 1 : -1;
        _scrollAccum.y += dy * 4 * dir;           // 4 wheel units per point = one notch per 30 pt
        _scrollAccum.x += -dx * 4 * dir;
        int vy = (int)(_scrollAccum.y / 40) * 40, vx = (int)(_scrollAccum.x / 40) * 40;
        if (vy || vx) {
            _scrollAccum.y -= vy; _scrollAccum.x -= vx;
            [self emitMouse:3 a:vy b:vx];
        }
        return;
    }
    if (_gesture != GSingle || !_tracking || ![touches containsObject:_tracking]) return;
    CGPoint p = [_tracking locationInView:self];
    if (_mode == 0) {
        if (_pendingDown) {
            if (hypot(p.x - _downPoint.x, p.y - _downPoint.y) < 6) return;
            [self emitTouch:0 at:_downPoint];     // movement started: press at the original spot, then drag
            _pendingDown = NO; _leftDown = YES;
        }
        [self emitTouch:1 at:p];
    } else {
        CGFloat dx = p.x - _lastPoint.x, dy = p.y - _lastPoint.y;
        CGFloat speed = hypot(dx, dy);
        CGFloat gain = _sensitivity * (1.0 + 0.15 * MIN(speed, 10.0));   // light pointer acceleration
        _remainder.x += dx * gain; _remainder.y += dy * gain;
        int mx = (int)_remainder.x, my = (int)_remainder.y;
        if (mx || my) { _remainder.x -= mx; _remainder.y -= my; [self emitMouse:0 a:mx b:my]; }
        if (hypot(p.x - _downPoint.x, p.y - _downPoint.y) > 6) _moved = YES;
    }
    _lastPoint = p;
}

- (BOOL)anyTouchLeft:(UIEvent *)event {
    for (UITouch *t in event.allTouches)
        if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) return YES;
    return NO;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_gesture == GScroll) {
        if ([self anyTouchLeft:event]) return;
        NSTimeInterval dur = ((UITouch *)touches.anyObject).timestamp - _scrollStart;
        if (_scrollMoved < 12 && dur < 0.4) {     // two-finger tap = right click
            if (_mode == 0) [self emitTouch:1 at:_scrollLast];
            [self click:1];
        }
        _gesture = GNone;
        return;
    }
    if (_gesture != GSingle || !_tracking || ![touches containsObject:_tracking]) return;
    NSTimeInterval ts = _tracking.timestamp;
    CGPoint p = [_tracking locationInView:self];
    if (_mode == 0) {
        if (_pendingDown) { [self emitTouch:0 at:_downPoint]; [self emitTouch:2 at:_downPoint]; }   // tap = click
        else if (_leftDown) [self emitTouch:2 at:p];
    } else {
        if (_dragLock) { [self emitMouse:2 a:0 b:0]; _tapValid = NO; }
        else if (!_moved && ts - _downTime < 0.3) { [self click:0]; _lastTapTime = ts; _tapValid = YES; }
        else _tapValid = NO;
    }
    _tracking = nil; _gesture = GNone;
    _pendingDown = _leftDown = _dragLock = NO;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_gesture == GScroll) { if (![self anyTouchLeft:event]) _gesture = GNone; return; }
    [self resetGesture];
}

@end

#pragma mark - Buttons / keys

typedef struct { const char *label; uint16_t vk; uint8_t flags; float w; uint8_t kind; } XDKeyDef;
// kind: 0 = normal key, 1 = sticky modifier (tap = one-shot, double-tap = lock), 2 = "switch language" macro
#define KEY(l, vk, w)   { l, vk, 0, w, 0 }
#define KEYE(l, vk, w)  { l, vk, 1, w, 0 }
#define MOD(l, vk, w, f) { l, vk, f, w, 1 }

@interface XDButton : UIButton
@property (nonatomic, assign) BOOL on;
@property (nonatomic, assign) const XDKeyDef *def;
@property (nonatomic, assign) NSTimeInterval lastTap;
- (instancetype)initWithTitle:(NSString *)t size:(CGFloat)sz;
@end

@implementation XDButton
- (instancetype)initWithTitle:(NSString *)t size:(CGFloat)sz {
    if ((self = [super initWithFrame:CGRectZero])) {
        [self setTitle:t forState:UIControlStateNormal];
        [self setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.titleLabel.font = [UIFont systemFontOfSize:sz];
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = 0.6;
        self.layer.cornerRadius = 6;
        [self refresh];
    }
    return self;
}
- (void)refresh {
    self.backgroundColor = self.on ? [UIColor colorWithRed:0.1 green:0.45 blue:0.9 alpha:1]
                         : self.highlighted ? [UIColor colorWithWhite:0.55 alpha:1] : [UIColor colorWithWhite:0.27 alpha:1];
}
- (void)setHighlighted:(BOOL)h { [super setHighlighted:h]; [self refresh]; }
- (void)setOn:(BOOL)on { _on = on; [self refresh]; }
@end

static const XDKeyDef kRow0[] = { KEY("Esc", XVK_ESCAPE, 1.3), KEY("F1", 0x70, 1), KEY("F2", 0x71, 1), KEY("F3", 0x72, 1), KEY("F4", 0x73, 1),
    KEY("F5", 0x74, 1), KEY("F6", 0x75, 1), KEY("F7", 0x76, 1), KEY("F8", 0x77, 1), KEY("F9", 0x78, 1), KEY("F10", 0x79, 1),
    KEY("F11", 0x7A, 1), KEY("F12", 0x7B, 1), KEYE("PrtSc", XVK_SNAPSHOT, 1.3) };
static const XDKeyDef kRow1[] = { KEY("`", XVK_OEM_3, 1), KEY("1", '1', 1), KEY("2", '2', 1), KEY("3", '3', 1), KEY("4", '4', 1),
    KEY("5", '5', 1), KEY("6", '6', 1), KEY("7", '7', 1), KEY("8", '8', 1), KEY("9", '9', 1), KEY("0", '0', 1),
    KEY("-", XVK_MINUS, 1), KEY("=", XVK_PLUS, 1), KEY("Bksp", XVK_BACK, 2) };
static const XDKeyDef kRow2[] = { KEY("Tab", XVK_TAB, 1.5), KEY("q", 'Q', 1), KEY("w", 'W', 1), KEY("e", 'E', 1), KEY("r", 'R', 1),
    KEY("t", 'T', 1), KEY("y", 'Y', 1), KEY("u", 'U', 1), KEY("i", 'I', 1), KEY("o", 'O', 1), KEY("p", 'P', 1),
    KEY("[", XVK_OEM_4, 1), KEY("]", XVK_OEM_6, 1), KEY("\\", XVK_OEM_5, 1.5) };
static const XDKeyDef kRow3[] = { KEY("Caps", XVK_CAPITAL, 1.8), KEY("a", 'A', 1), KEY("s", 'S', 1), KEY("d", 'D', 1), KEY("f", 'F', 1),
    KEY("g", 'G', 1), KEY("h", 'H', 1), KEY("j", 'J', 1), KEY("k", 'K', 1), KEY("l", 'L', 1), KEY(";", XVK_OEM_1, 1),
    KEY("'", XVK_OEM_7, 1), KEY("Enter", XVK_RETURN, 2.2) };
static const XDKeyDef kRow4[] = { MOD("Shift", XVK_SHIFT, 2.5, 0), KEY("z", 'Z', 1), KEY("x", 'X', 1), KEY("c", 'C', 1), KEY("v", 'V', 1),
    KEY("b", 'B', 1), KEY("n", 'N', 1), KEY("m", 'M', 1), KEY(",", XVK_COMMA, 1), KEY(".", XVK_PERIOD, 1),
    KEY("/", XVK_OEM_2, 1), KEYE("\u2191", XVK_UP, 1.2) };
static const XDKeyDef kRow5[] = { MOD("Ctrl", XVK_CONTROL, 1.5, 0), MOD("Win", XVK_LWIN, 1.3, 1), MOD("Alt", XVK_MENU, 1.3, 0),
    KEY("Space", XVK_SPACE, 5.5), { "Lang", 0, 0, 1.4, 2 }, KEYE("\u2190", XVK_LEFT, 1.1), KEYE("\u2193", XVK_DOWN, 1.1), KEYE("\u2192", XVK_RIGHT, 1.1) };
static const XDKeyDef kRow6[] = { KEYE("Ins", XVK_INSERT, 1), KEYE("Del", XVK_DELETE, 1), KEYE("Home", XVK_HOME, 1),
    KEYE("End", XVK_END, 1), KEYE("PgUp", XVK_PRIOR, 1), KEYE("PgDn", XVK_NEXT, 1) };
static const struct { const XDKeyDef *keys; int n; } kRows[] = {
    { kRow0, 14 }, { kRow1, 14 }, { kRow2, 14 }, { kRow3, 13 }, { kRow4, 12 }, { kRow5, 8 }, { kRow6, 6 } };
#define KEY_ROWS 7

static const XDKeyDef kMedia[] = { KEYE("Prev", XVK_PREV_TRACK, 1), KEYE("Play/Pause", XVK_PLAY_PAUSE, 1.4), KEYE("Next", XVK_NEXT_TRACK, 1),
    KEYE("Stop", XVK_STOP, 1), KEYE("Vol -", XVK_VOL_DOWN, 1), KEYE("Vol +", XVK_VOL_UP, 1), KEYE("Mute", XVK_VOL_MUTE, 1) };
#define MEDIA_N 7

// Hidden first responder: shows the iOS keyboard (any language, incl. Arabic) and forwards typed text.
@interface XDKeyCatcher : UIView <UIKeyInput>
@property (nonatomic, copy) void (^onText)(NSString *);
@property (nonatomic, copy) void (^onBackspace)(void);
@property (nonatomic, copy) void (^onEnter)(void);
@property (nonatomic) UITextAutocorrectionType autocorrectionType;
@property (nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property (nonatomic) UITextSpellCheckingType spellCheckingType;
@end

@implementation XDKeyCatcher
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        _autocorrectionType = UITextAutocorrectionTypeNo;
        _autocapitalizationType = UITextAutocapitalizationTypeNone;
        _spellCheckingType = UITextSpellCheckingTypeNo;
    }
    return self;
}
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }   // always YES so the delete key keeps working
- (void)insertText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) { if (_onEnter) _onEnter(); }
    else if (_onText) _onText(text);
}
- (void)deleteBackward { if (_onBackspace) _onBackspace(); }
@end

#pragma mark - Controller

enum { PNone = 0, PMouse, PKeys, PMedia, PSettings };

@interface XDController : UIViewController <XDServerDelegate>
@property (nonatomic, strong) XDServer *server;
@property (nonatomic, strong) XDView *xdView;
@end

@implementation XDController {
    UILabel *_status, *_mediaLabel, *_hint;
    UIView *_dock, *_panelHost, *_blank;
    NSArray<UIView *> *_panels;                    // indexed by panel id - 1
    NSMutableArray<XDButton *> *_dockButtons;
    XDButton *_tab;
    int _active;
    BOOL _collapsed, _blanked, _textOn;
    CGFloat _kbHeight;
    XDKeyCatcher *_catcher;
    // keys
    NSMutableArray<XDButton *> *_keyButtons;
    NSMutableDictionary<NSNumber *, NSNumber *> *_modState;      // vk -> 0 off / 1 latched / 2 locked
    NSMutableDictionary<NSNumber *, XDButton *> *_modButtons;
    NSTimer *_repeat;
    XDButton *_repeatBtn;
    // settings widgets
    UILabel *_vQ, *_vF, *_vS, *_vB, *_vM;
    UISlider *_sQ, *_sF, *_sS, *_sB, *_sM;
    UISwitch *_swPower, *_swNatural;
    UISegmentedControl *_segBlank, *_segMouse;
    NSTimer *_idleTimer;
    CFTimeInterval _lastActivity;
    float _origBrightness;
}

- (void)loadView {
    self.xdView = [[XDView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.view = self.xdView;
}

#pragma mark Building UI

static UILabel *Label(NSString *t, CGFloat size, UIColor *c) {
    UILabel *l = [[UILabel alloc] init];
    l.text = t; l.font = [UIFont systemFontOfSize:size]; l.textColor = c ?: [UIColor whiteColor];
    return l;
}

- (UIView *)newPanel {
    UIView *p = [[UIView alloc] init];
    p.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
    p.hidden = YES;
    [_panelHost addSubview:p];
    return p;
}

- (UISlider *)slider:(float)mn max:(float)mx value:(float)v tag:(int)tag in:(UIView *)p {
    UISlider *s = [[UISlider alloc] init];
    s.minimumValue = mn; s.maximumValue = mx; s.value = v; s.tag = tag;
    [s addTarget:self action:@selector(settingChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:s];
    return s;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    XDSettings *S = [XDSettings shared];
    self.view.clipsToBounds = YES;

    _status = Label(@"XDisplay Lite\n\nWaiting for the PC...\nStart xdisplay-host.exe and keep the USB cable plugged in.", 22,
                    [UIColor colorWithWhite:0.7 alpha:1]);
    _status.numberOfLines = 0;
    _status.textAlignment = NSTextAlignmentCenter;
    _status.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _status.frame = self.view.bounds;
    [self.view addSubview:_status];

    _panelHost = [[UIView alloc] init];
    [self.view addSubview:_panelHost];

    // --- Mouse panel
    UIView *pm = [self newPanel];
    _segMouse = [[UISegmentedControl alloc] initWithItems:@[ @"Touch screen", @"Trackpad" ]];
    _segMouse.selectedSegmentIndex = S.mouseMode;
    _segMouse.tag = 21;
    [_segMouse addTarget:self action:@selector(settingChanged:) forControlEvents:UIControlEventValueChanged];
    [pm addSubview:_segMouse];
    NSArray *mb = @[ @"Left", @"Middle", @"Right" ];
    for (int i = 0; i < 3; i++) {
        XDButton *b = [[XDButton alloc] initWithTitle:mb[i] size:17];
        b.tag = 100 + i;
        [b addTarget:self action:@selector(mouseBtnDown:) forControlEvents:UIControlEventTouchDown];
        [b addTarget:self action:@selector(mouseBtnUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [pm addSubview:b];
    }
    UIView *scrollPad = [[UIView alloc] init];
    scrollPad.backgroundColor = [UIColor colorWithWhite:0.2 alpha:1];
    scrollPad.layer.cornerRadius = 8;
    scrollPad.tag = 110;
    UILabel *sl = Label(@"Drag here to scroll", 14, [UIColor colorWithWhite:0.65 alpha:1]);
    sl.textAlignment = NSTextAlignmentCenter; sl.tag = 111;
    [scrollPad addSubview:sl];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(scrollPan:)];
    [scrollPad addGestureRecognizer:pan];
    [pm addSubview:scrollPad];
    _hint = Label(@"Touch screen: tap = click, drag = drag, two-finger tap = right click, two-finger drag = scroll.\nTrackpad: move the cursor anywhere on the PC (all monitors); tap = click, tap-then-drag = drag.", 12,
                  [UIColor colorWithWhite:0.6 alpha:1]);
    _hint.numberOfLines = 0;
    [pm addSubview:_hint];

    // --- Keys panel
    UIView *pk = [self newPanel];
    _keyButtons = [NSMutableArray array];
    _modState = [NSMutableDictionary dictionary];
    _modButtons = [NSMutableDictionary dictionary];
    for (int r = 0; r < KEY_ROWS; r++) {
        for (int c = 0; c < kRows[r].n; c++) {
            const XDKeyDef *d = &kRows[r].keys[c];
            XDButton *b = [[XDButton alloc] initWithTitle:[NSString stringWithUTF8String:d->label] size:14];
            b.def = d;
            b.tag = r * 100 + c;
            [self wireKey:b];
            [pk addSubview:b];
            [_keyButtons addObject:b];
            if (d->kind == 1) _modButtons[@(d->vk)] = b;
        }
    }

    // --- Media panel
    UIView *pmed = [self newPanel];
    for (int i = 0; i < MEDIA_N; i++) {
        XDButton *b = [[XDButton alloc] initWithTitle:[NSString stringWithUTF8String:kMedia[i].label] size:16];
        b.def = &kMedia[i];
        b.tag = 1000 + i;
        [self wireKey:b];
        [pmed addSubview:b];
    }
    _mediaLabel = Label(@"Nothing playing", 17, [UIColor colorWithWhite:0.85 alpha:1]);
    _mediaLabel.textAlignment = NSTextAlignmentCenter;
    _mediaLabel.numberOfLines = 2;
    [pmed addSubview:_mediaLabel];

    // --- Settings panel
    UIView *ps = [self newPanel];
    _sQ = [self slider:30 max:95 value:S.quality tag:1 in:ps];
    _sF = [self slider:10 max:60 value:S.fps tag:2 in:ps];
    _sS = [self slider:50 max:100 value:S.scale tag:3 in:ps];
    _sB = [self slider:0.05 max:1 value:S.brightness tag:4 in:ps];
    _sM = [self slider:0.5 max:3 value:S.sensitivity tag:5 in:ps];
    _vQ = Label(@"", 14, nil); _vF = Label(@"", 14, nil); _vS = Label(@"", 14, nil); _vB = Label(@"", 14, nil); _vM = Label(@"", 14, nil);
    NSArray *names = @[ @"Quality", @"FPS", @"Resolution", @"Brightness", @"Pointer speed" ];
    NSArray *vals = @[ _vQ, _vF, _vS, _vB, _vM ];
    for (int i = 0; i < 5; i++) {
        UILabel *n = Label(names[i], 14, nil); n.tag = 300 + i; [ps addSubview:n];
        UILabel *v = vals[i]; v.textAlignment = NSTextAlignmentRight; [ps addSubview:v];
    }
    UILabel *l1 = Label(@"Power save", 15, nil); l1.tag = 310; [ps addSubview:l1];
    _swPower = [[UISwitch alloc] init]; _swPower.on = S.powerSave; _swPower.tag = 11;
    [_swPower addTarget:self action:@selector(settingChanged:) forControlEvents:UIControlEventValueChanged];
    [ps addSubview:_swPower];
    UILabel *l2 = Label(@"Natural scrolling", 15, nil); l2.tag = 311; [ps addSubview:l2];
    _swNatural = [[UISwitch alloc] init]; _swNatural.on = S.naturalScroll; _swNatural.tag = 12;
    [_swNatural addTarget:self action:@selector(settingChanged:) forControlEvents:UIControlEventValueChanged];
    [ps addSubview:_swNatural];
    UILabel *l3 = Label(@"Blank when untouched", 15, nil); l3.tag = 312; [ps addSubview:l3];
    _segBlank = [[UISegmentedControl alloc] initWithItems:@[ @"Off", @"1 min", @"5 min", @"10 min" ]];
    int bi = S.autoBlank == 1 ? 1 : S.autoBlank == 5 ? 2 : S.autoBlank == 10 ? 3 : 0;
    _segBlank.selectedSegmentIndex = bi; _segBlank.tag = 20;
    [_segBlank addTarget:self action:@selector(settingChanged:) forControlEvents:UIControlEventValueChanged];
    [ps addSubview:_segBlank];
    UILabel *l4 = Label(@"Power save: brightness 25% max, 15 fps, quality 50, resolution 75% max.\nBlank = black screen and no video until you tap.", 12,
                        [UIColor colorWithWhite:0.6 alpha:1]);
    l4.numberOfLines = 0; l4.tag = 313; [ps addSubview:l4];
    _panels = @[ pm, pk, pmed, ps ];

    // --- Dock
    _dock = [[UIView alloc] init];
    _dock.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.9];
    [self.view addSubview:_dock];
    NSArray *dn = @[ @"Mouse", @"Keys", @"Abc", @"Media", @"Settings", @"Blank", @"Hide" ];
    _dockButtons = [NSMutableArray array];
    for (int i = 0; i < 7; i++) {
        XDButton *b = [[XDButton alloc] initWithTitle:dn[i] size:15];
        b.tag = 200 + i;
        [b addTarget:self action:@selector(dockTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_dock addSubview:b];
        [_dockButtons addObject:b];
    }
    _tab = [[XDButton alloc] initWithTitle:@"Menu" size:14];
    _tab.hidden = YES; _tab.alpha = 0.7;
    [_tab addTarget:self action:@selector(showDock) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_tab];

    // --- Blank overlay + hidden text catcher
    _blank = [[UIView alloc] init];
    _blank.backgroundColor = [UIColor blackColor];
    _blank.hidden = YES;
    UIButton *wake = [UIButton buttonWithType:UIButtonTypeCustom];
    wake.frame = [UIScreen mainScreen].bounds;
    wake.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [wake addTarget:self action:@selector(wake) forControlEvents:UIControlEventTouchUpInside];
    [_blank addSubview:wake];
    [self.view addSubview:_blank];

    __weak XDController *w = self;
    _catcher = [[XDKeyCatcher alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
    _catcher.onText = ^(NSString *t) { [w noteActivity]; [w.server sendText:t]; };
    _catcher.onBackspace = ^{ [w noteActivity]; [w tapKey:XVK_BACK flags:0]; };
    _catcher.onEnter = ^{ [w noteActivity]; [w tapKey:XVK_RETURN flags:0]; };
    [self.view addSubview:_catcher];

    // --- Server + pointer wiring
    self.server = [[XDServer alloc] init];
    self.server.delegate = self;
    self.xdView.touchHandler = ^(uint8_t a, uint16_t x, uint16_t y) { [w.server sendTouch:a x:x y:y]; };
    self.xdView.mouseHandler = ^(uint8_t k, int16_t a, int16_t b) { [w.server sendMouse:k a:a b:b]; };
    self.xdView.activityHandler = ^{ [w noteActivity]; };
    [self applySettingsToView];
    [self refreshSettingLabels];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(keyboardChanged:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [nc addObserver:self selector:@selector(keyboardHidden:) name:UIKeyboardWillHideNotification object:nil];
    [nc addObserver:self selector:@selector(appActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appInactive) name:UIApplicationWillResignActiveNotification object:nil];

    _lastActivity = CACurrentMediaTime();
    _idleTimer = [NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(idleTick) userInfo:nil repeats:YES];
    [self.server start];
}

#pragma mark Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat dockH = 46, bottom = H - _kbHeight;
    _blank.frame = self.view.bounds;
    _dock.frame = CGRectMake(0, bottom - dockH, W, dockH);
    _dock.hidden = _collapsed;
    _tab.frame = CGRectMake(W - 92, bottom - 42, 84, 34);
    _tab.hidden = !_collapsed;
    CGFloat bw = (W - 8 * 8) / 7;
    for (int i = 0; i < 7; i++) _dockButtons[i].frame = CGRectMake(8 + i * (bw + 8), 6, bw, 34);

    CGFloat ph = [self panelHeight:_active];
    _panelHost.frame = CGRectMake(0, bottom - dockH - ph, W, ph);
    _panelHost.hidden = (_active == PNone || _collapsed);
    for (int i = 0; i < 4; i++) {
        UIView *p = _panels[i];
        p.frame = _panelHost.bounds;
        p.hidden = (_active != i + 1);
    }
    if (_active != PNone) [self layoutPanel:_active size:CGSizeMake(W, ph)];

    for (int i = 0; i < 7; i++) {
        BOOL on = (i == 0 && _active == PMouse) || (i == 1 && _active == PKeys) || (i == 2 && _textOn)
               || (i == 3 && _active == PMedia) || (i == 4 && _active == PSettings) || (i == 5 && _blanked);
        _dockButtons[i].on = on;
    }

    CGFloat k = USE_NATIVE_PIXELS ? [UIScreen mainScreen].scale : 1.0;
    [self.server sendHelloWidth:(int)lrint(W * k) height:(int)lrint(H * k)];
}

- (CGFloat)panelHeight:(int)p {
    switch (p) {
        case PMouse: return 150;
        case PKeys: return 7 * 41 + 10;
        case PMedia: return 130;
        case PSettings: return 232;
        default: return 0;
    }
}

- (void)layoutPanel:(int)which size:(CGSize)sz {
    CGFloat W = sz.width;
    UIView *p = _panels[which - 1];
    if (which == PMouse) {
        _segMouse.frame = CGRectMake(12, 10, 260, 30);
        CGFloat bw = 110, x = 12;
        for (int i = 0; i < 3; i++) { [p viewWithTag:100 + i].frame = CGRectMake(x, 50, bw, 90); x += bw + 8; }
        UIView *sp = [p viewWithTag:110];
        sp.frame = CGRectMake(x + 4, 10, 120, 130);
        [sp viewWithTag:111].frame = sp.bounds;
        CGFloat hx = x + 136;
        _hint.frame = CGRectMake(hx, 8, MAX(W - hx - 12, 120), 134);
    } else if (which == PKeys) {
        CGFloat y = 5, rh = 37;
        for (int r = 0; r < KEY_ROWS; r++) {
            float total = 0;
            for (int c = 0; c < kRows[r].n; c++) total += kRows[r].keys[c].w;
            CGFloat unit = (W - 8 - 3.0 * (kRows[r].n - 1)) / total, x = 4;
            for (int c = 0; c < kRows[r].n; c++) {
                CGFloat bw = unit * kRows[r].keys[c].w;
                XDButton *b = nil;
                for (XDButton *kb in _keyButtons) if (kb.def == &kRows[r].keys[c]) { b = kb; break; }
                b.frame = CGRectMake(x, y, bw, rh);
                x += bw + 3;
            }
            y += rh + 4;
        }
    } else if (which == PMedia) {
        CGFloat unit = (W - 16 - 6 * 8) / 8.4, x = 8;
        for (int i = 0; i < MEDIA_N; i++) {
            CGFloat bw = unit * kMedia[i].w;
            [p viewWithTag:1000 + i].frame = CGRectMake(x, 12, bw, 56);
            x += bw + 8;
        }
        _mediaLabel.frame = CGRectMake(12, 76, W - 24, 46);
    } else if (which == PSettings) {
        CGFloat colW = (W - 36) / 2;
        UISlider *sl[5] = { _sQ, _sF, _sS, _sB, _sM };
        UILabel *vl[5] = { _vQ, _vF, _vS, _vB, _vM };
        for (int i = 0; i < 5; i++) {
            CGFloat y = 10 + i * 42;
            [p viewWithTag:300 + i].frame = CGRectMake(12, y, 100, 30);
            sl[i].frame = CGRectMake(114, y, colW - 114 - 60, 30);
            vl[i].frame = CGRectMake(12 + colW - 58, y, 58, 30);
        }
        CGFloat rx = 24 + colW;
        [p viewWithTag:310].frame = CGRectMake(rx, 12, colW - 70, 30);
        _swPower.frame = CGRectMake(rx + colW - 55, 12, 51, 31);
        [p viewWithTag:311].frame = CGRectMake(rx, 54, colW - 70, 30);
        _swNatural.frame = CGRectMake(rx + colW - 55, 54, 51, 31);
        [p viewWithTag:312].frame = CGRectMake(rx, 96, colW, 24);
        _segBlank.frame = CGRectMake(rx, 124, colW, 30);
        [p viewWithTag:313].frame = CGRectMake(rx, 164, colW, 56);
    }
}

#pragma mark Keys

- (void)wireKey:(XDButton *)b {
    if (b.def->kind == 1 && b.def->flags != 2 && [self isModifierVK:b.def->vk]) {
        [b addTarget:self action:@selector(modTapped:) forControlEvents:UIControlEventTouchUpInside];
    } else if (b.def->kind == 2) {
        [b addTarget:self action:@selector(langTapped:) forControlEvents:UIControlEventTouchUpInside];
    } else {
        [b addTarget:self action:@selector(keyDown:) forControlEvents:UIControlEventTouchDown];
        [b addTarget:self action:@selector(keyUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    }
}

- (BOOL)isModifierVK:(int)vk { return vk == XVK_SHIFT || vk == XVK_CONTROL || vk == XVK_MENU || vk == XVK_LWIN; }

- (void)tapKey:(uint16_t)vk flags:(uint8_t)f {
    [self.server sendKey:0 vk:vk flags:f];
    [self.server sendKey:1 vk:vk flags:f];
}

- (void)modTapped:(XDButton *)b {
    [self noteActivity];
    int vk = b.def->vk, f = b.def->flags;
    int st = [_modState[@(vk)] intValue];
    CFTimeInterval now = CACurrentMediaTime();
    if (st == 0) { st = 1; b.lastTap = now; [self.server sendKey:0 vk:vk flags:f]; }
    else if (st == 1 && now - b.lastTap < 0.4) { st = 2; }          // double-tap = lock
    else { st = 0; [self.server sendKey:1 vk:vk flags:f]; }
    _modState[@(vk)] = @(st);
    b.on = st != 0;
    b.alpha = st == 2 ? 1.0 : 0.9;
}

- (void)releaseLatchedModifiers {
    for (NSNumber *vk in _modButtons) {
        if ([_modState[vk] intValue] == 1) {
            XDButton *b = _modButtons[vk];
            [self.server sendKey:1 vk:(uint16_t)vk.intValue flags:b.def->flags];
            _modState[vk] = @0;
            b.on = NO;
        }
    }
}

- (void)langTapped:(XDButton *)b {   // Alt+Shift: switch the Windows input language (e.g. English <-> Arabic)
    [self noteActivity];
    [self.server sendKey:0 vk:XVK_MENU flags:0];
    [self.server sendKey:0 vk:XVK_SHIFT flags:0];
    [self.server sendKey:1 vk:XVK_SHIFT flags:0];
    [self.server sendKey:1 vk:XVK_MENU flags:0];
}

- (void)keyDown:(XDButton *)b {
    [self noteActivity];
    [self.server sendKey:0 vk:b.def->vk flags:b.def->flags];
    [_repeat invalidate];
    _repeatBtn = b;
    _repeat = [NSTimer scheduledTimerWithTimeInterval:0.45 target:self selector:@selector(repeatStart) userInfo:nil repeats:NO];
}

- (void)repeatStart {   // held key: auto-repeat (Backspace, arrows, volume...)
    _repeat = [NSTimer scheduledTimerWithTimeInterval:0.05 target:self selector:@selector(repeatFire) userInfo:nil repeats:YES];
}

- (void)repeatFire {
    if (_repeatBtn) [self.server sendKey:0 vk:_repeatBtn.def->vk flags:_repeatBtn.def->flags];
}

- (void)keyUp:(XDButton *)b {
    [_repeat invalidate]; _repeat = nil; _repeatBtn = nil;
    [self.server sendKey:1 vk:b.def->vk flags:b.def->flags];
    [self releaseLatchedModifiers];
}

#pragma mark Mouse panel

- (void)mouseBtnDown:(UIButton *)b { [self noteActivity]; [self.server sendMouse:1 a:(int16_t)(b.tag - 100) b:0]; }
- (void)mouseBtnUp:(UIButton *)b { [self.server sendMouse:2 a:(int16_t)(b.tag - 100) b:0]; }

- (void)scrollPan:(UIPanGestureRecognizer *)g {
    [self noteActivity];
    CGPoint t = [g translationInView:g.view];
    [g setTranslation:CGPointZero inView:g.view];
    static CGPoint acc;
    if (g.state == UIGestureRecognizerStateBegan) acc = CGPointZero;
    CGFloat dir = [XDSettings shared].naturalScroll ? 1 : -1;
    acc.y += t.y * 4 * dir; acc.x += -t.x * 4 * dir;
    int vy = (int)(acc.y / 40) * 40, vx = (int)(acc.x / 40) * 40;
    if (vy || vx) { acc.y -= vy; acc.x -= vx; [self.server sendMouse:3 a:(int16_t)vy b:(int16_t)vx]; }
}

#pragma mark Dock / panels

- (void)dockTapped:(XDButton *)b {
    [self noteActivity];
    switch (b.tag - 200) {
        case 0: [self togglePanel:PMouse]; break;
        case 1: [self togglePanel:PKeys]; break;
        case 2: [self toggleText]; break;
        case 3: [self togglePanel:PMedia]; break;
        case 4: [self togglePanel:PSettings]; break;
        case 5: [self setBlanked:YES]; break;
        case 6: _collapsed = YES; [self.view setNeedsLayout]; break;
    }
}

- (void)showDock { _collapsed = NO; [self noteActivity]; [self.view setNeedsLayout]; }

- (void)togglePanel:(int)p {
    _active = (_active == p) ? PNone : p;
    [self.view setNeedsLayout];
}

- (void)toggleText {
    _textOn = !_textOn;
    if (_textOn) [_catcher becomeFirstResponder]; else [_catcher resignFirstResponder];
    [self.view setNeedsLayout];
}

- (void)keyboardChanged:(NSNotification *)n {
    CGRect f = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    f = [self.view convertRect:[self.view.window convertRect:f fromWindow:nil] fromView:nil];
    _kbHeight = MAX(0, self.view.bounds.size.height - f.origin.y);
    [self.view setNeedsLayout];
}

- (void)keyboardHidden:(NSNotification *)n {
    _kbHeight = 0; _textOn = NO;
    [self.view setNeedsLayout];
}

#pragma mark Settings / power

- (void)settingChanged:(UIControl *)c {
    XDSettings *S = [XDSettings shared];
    switch (c.tag) {
        case 1: S.quality = (int)lrintf(((UISlider *)c).value); break;
        case 2: S.fps = (int)lrintf(((UISlider *)c).value); break;
        case 3: S.scale = ((int)lrintf(((UISlider *)c).value) / 5) * 5; break;
        case 4: S.brightness = ((UISlider *)c).value; break;
        case 5: S.sensitivity = ((UISlider *)c).value; break;
        case 11: S.powerSave = ((UISwitch *)c).on; break;
        case 12: S.naturalScroll = ((UISwitch *)c).on; break;
        case 20: { int m[4] = { 0, 1, 5, 10 }; S.autoBlank = m[((UISegmentedControl *)c).selectedSegmentIndex]; break; }
        case 21: S.mouseMode = (int)((UISegmentedControl *)c).selectedSegmentIndex; [self.xdView resetGesture]; break;
    }
    [S save];
    [self noteActivity];
    [self applySettingsToView];
    [self refreshSettingLabels];
    [self applyBrightness];
    [self pushConfig];
}

- (void)applySettingsToView {
    XDSettings *S = [XDSettings shared];
    self.xdView.mode = S.mouseMode;
    self.xdView.sensitivity = S.sensitivity;
    self.xdView.naturalScroll = S.naturalScroll;
}

- (void)refreshSettingLabels {
    XDSettings *S = [XDSettings shared];
    _vQ.text = [NSString stringWithFormat:@"%d%%", S.quality];
    _vF.text = [NSString stringWithFormat:@"%d", S.fps];
    _vS.text = [NSString stringWithFormat:@"%d%%", S.scale];
    _vB.text = [NSString stringWithFormat:@"%d%%", (int)lrintf(S.brightness * 100)];
    _vM.text = [NSString stringWithFormat:@"%.1fx", S.sensitivity];
}

- (void)applyBrightness {
    [UIScreen mainScreen].brightness = _blanked ? 0.0f : [[XDSettings shared] effBrightness];
}

- (void)pushConfig {
    XDSettings *S = [XDSettings shared];
    [self.server sendConfigQuality:S.effQuality fps:_blanked ? 0 : S.effFps scale:S.effScale];
}

- (void)setBlanked:(BOOL)b {
    _blanked = b;
    _blank.hidden = !b;
    if (b && _textOn) { _textOn = NO; [_catcher resignFirstResponder]; }
    [self applyBrightness];
    [self pushConfig];
    [self.view setNeedsLayout];
    [self noteActivity];
}

- (void)wake { [self setBlanked:NO]; }

- (void)noteActivity { _lastActivity = CACurrentMediaTime(); }

- (void)idleTick {
    int mins = [XDSettings shared].autoBlank;
    if (mins > 0 && !_blanked && CACurrentMediaTime() - _lastActivity > mins * 60.0) [self setBlanked:YES];
}

- (void)appActive {
    _origBrightness = [UIScreen mainScreen].brightness;   // system value (we restore it when leaving)
    [self applyBrightness];
}

- (void)appInactive {
    [UIScreen mainScreen].brightness = _origBrightness;
    [_repeat invalidate]; _repeat = nil;
}

#pragma mark Server delegate

- (void)server:(XDServer *)s didDecodeFrame:(CGImageRef)img {
    self.xdView.imageSize = CGSizeMake(CGImageGetWidth(img), CGImageGetHeight(img));
    [self.xdView showImage:img];
    _status.hidden = YES;
}

- (void)serverConnectionChanged:(XDServer *)s {
    if (s.connected) {
        [self pushConfig];
    } else {
        [self.xdView resetGesture];
        [self.xdView showImage:NULL];
        _status.text = @"XDisplay Lite\n\nDisconnected.\nWaiting for the PC...";
        _status.hidden = NO;
        _mediaLabel.text = @"Nothing playing";
    }
}

- (void)server:(XDServer *)s nowPlaying:(NSString *)text status:(int)status {
    if (status == 0 || text.length == 0) { _mediaLabel.text = @"Nothing playing"; return; }
    NSArray *parts = [text componentsSeparatedByString:@"\n"];
    NSString *title = parts.firstObject, *artist = parts.count > 1 ? parts[1] : @"";
    _mediaLabel.text = [NSString stringWithFormat:@"%@ %@%@%@", status == 1 ? @"Playing:" : @"Paused:", title,
                        artist.length ? @" - " : @"", artist];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }

@end

#pragma mark - App

@interface XDAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation XDAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[XDController alloc] init];
    [self.window makeKeyAndVisible];
    app.idleTimerDisabled = YES;   // keep the screen awake while used as a monitor
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([XDAppDelegate class]));
    }
}
