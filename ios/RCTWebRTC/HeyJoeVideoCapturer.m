#import "HeyJoeVideoCapturer.h"
#import <WebRTC/RTCCVPixelBuffer.h>
#import <WebRTC/RTCVideoFrameBuffer.h>
#import <UIKit/UIKit.h>
#import <Accelerate/Accelerate.h>

static HeyJoeVideoCapturer *_sharedInstance = nil;

// Queue-specific keys for detecting current queue in dealloc
static void *kCaptureQueueSpecificKey = &kCaptureQueueSpecificKey;
static void *kRecordingQueueSpecificKey = &kRecordingQueueSpecificKey;

/// Exact 16:9 only. Any tolerance lets 4:3 through, which is the whole problem.
static BOOL HJIsSixteenNine(int32_t width, int32_t height) {
    int32_t longSide = MAX(width, height);
    int32_t shortSide = MIN(width, height);
    if (shortSide <= 0) return NO;
    return (longSide * 9) == (shortSide * 16);
}

/// Largest centered 16:9 (9:16 for portrait frames) crop of a width×height frame.
/// Everything we emit — WebRTC frames and recording files — must be 16:9: the
/// capturer USED TO pick the highest-resolution capture format outright, which on the
/// front camera and on older phones' back cameras is a 4:3 sensor format, and scaling
/// that 4:3 straight into 16:9 output stretched the image for everyone in the meeting.
/// bestFormatForDevice now PREFERS a native 16:9 format, so on any device that has one
/// this crop is a no-op (its own math leaves an already-16:9 frame untouched). It stays
/// as the fallback for devices that expose no 16:9 format at the target frame rate.
/// All fields are rounded down to even values for 4:2:0 chroma alignment.
static CGRect HJCenteredSixteenNineCrop(int width, int height) {
    BOOL landscape = width > height;
    int64_t longSide = landscape ? width : height;
    int64_t shortSide = landscape ? height : width;

    if (longSide * 9 > shortSide * 16) {
        longSide = (shortSide * 16) / 9;
    } else {
        shortSide = (longSide * 9) / 16;
    }

    int cropW = (int)(landscape ? longSide : shortSide) & ~1;
    int cropH = (int)(landscape ? shortSide : longSide) & ~1;
    return CGRectMake(((width - cropW) / 2) & ~1, ((height - cropH) / 2) & ~1, cropW, cropH);
}

#pragma mark - HeyJoeVideoCapturer Private Interface

@interface HeyJoeVideoCapturer () <AVCaptureAudioDataOutputSampleBufferDelegate>

// captureQueue owns these
@property (nonatomic, strong) AVCaptureSession *captureSession;
@property (nonatomic, strong) AVCaptureDeviceInput *videoInput;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (nonatomic, strong) AVCaptureVideoDataOutput *videoDataOutput;
@property (nonatomic, strong) AVCaptureAudioDataOutput *audioDataOutput;

// recordingQueue owns these
@property (nonatomic, strong) AVAssetWriter *assetWriter;
@property (nonatomic, strong) AVAssetWriterInput *videoWriterInput;
@property (nonatomic, strong) AVAssetWriterInput *audioWriterInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *pixelBufferAdaptor;
@property (nonatomic, strong) NSURL *recordingURL;
@property (nonatomic, assign) BOOL hasWrittenFirstVideoFrame;
@property (nonatomic, assign) CMTime recordingStartTime;

// Delivered-fps monitor: counts frames appended per rolling wall-clock window to
// detect thermal/encode throttle (the take dropping to ~20fps). Posts
// HeyJoeLowFpsDetected once per take when it sustains below the floor.
@property (nonatomic, assign) NSInteger fpsWindowFrames;
@property (nonatomic, assign) CFTimeInterval fpsWindowStart;
@property (nonatomic, assign) BOOL lowFpsNotified;
@property (nonatomic, assign) BOOL audioWriterInputAdded;
@property (nonatomic, strong, nullable) NSError *recordingSetupError;
@property (nonatomic, assign) int encodedFrameCount;
@property (nonatomic, assign) int audioFrameCount;
@property (nonatomic, assign) float audioPeakAbs;   // running |max| over the take's first seconds
@property (nonatomic) CVPixelBufferPoolRef scaleBufferPool;
@property (nonatomic, assign) int writerTargetWidth;
@property (nonatomic, assign) int writerTargetHeight;

// Queues
@property (nonatomic, strong) dispatch_queue_t captureQueue;
@property (nonatomic, strong) dispatch_queue_t recordingQueue;
@property (nonatomic, strong) dispatch_queue_t videoOutputQueue;
@property (nonatomic, strong) dispatch_queue_t audioOutputQueue;

// Atomic properties (redeclared readwrite internally)
@property (atomic, assign) BOOL recordingActive;
@property (atomic, assign) BOOL isCapturing;
@property (atomic, assign) int videoWidth;
@property (atomic, assign) int videoHeight;
@property (atomic, assign) BOOL recordingStarting;

// Recording state (readwrite internally, only on recordingQueue)
@property (nonatomic, assign) HJRecordingState recordingState;

// Generation counter for capture sessions — incremented on every startCapture.
// _teardownCaptureSession checks this to avoid destroying a newer session.
@property (nonatomic, assign) NSUInteger captureGeneration;

// Completion handler for pending stop recording
@property (nonatomic, copy, nullable) void (^recordingCompletionHandler)(NSURL * _Nullable, NSError * _Nullable);

// Cached device orientation — updated via notification instead of per-frame dispatch_sync.
// Atomic because it's written on main queue but read on recordingQueue.
@property (atomic, assign) UIDeviceOrientation cachedDeviceOrientation;

// Cached camera position. Rotation metadata is produced on videoOutputQueue while
// videoInput is owned by captureQueue, so the position must not be read cross-queue.
// Kept in sync by the videoInput setter below, so every assignment site updates it.
@property (atomic, assign) AVCaptureDevicePosition cachedCameraPosition;

// Audio-integrity guard. A take with degraded or absent audio is worthless and
// cannot be recovered after the fact, so we refuse to keep recording one.
@property (nonatomic, assign) BOOL audioGuardChecked;
@property (nonatomic, assign) NSTimeInterval firstVideoFrameWallClock;
@property (nonatomic, assign) BOOL audioAbsenceReported;

@end

@implementation HeyJoeVideoCapturer

#pragma mark - Shared Instance

+ (instancetype)sharedInstance {
    return _sharedInstance;
}

+ (void)setSharedInstance:(HeyJoeVideoCapturer *)instance {
    _sharedInstance = instance;
}

#pragma mark - Initialization

- (instancetype)initWithDelegate:(id<RTCVideoCapturerDelegate>)delegate {
    self = [super initWithDelegate:delegate];
    if (self) {
        _captureQueue = dispatch_queue_create("com.heyjoe.capturer.capture", DISPATCH_QUEUE_SERIAL);
        _recordingQueue = dispatch_queue_create("com.heyjoe.capturer.recording", DISPATCH_QUEUE_SERIAL);
        _videoOutputQueue = dispatch_queue_create("com.heyjoe.capturer.videoOutput", DISPATCH_QUEUE_SERIAL);
        _audioOutputQueue = dispatch_queue_create("com.heyjoe.capturer.audioOutput", DISPATCH_QUEUE_SERIAL);

        // Set queue-specific keys so dealloc can detect if it's already on the target queue
        dispatch_queue_set_specific(_captureQueue, kCaptureQueueSpecificKey, kCaptureQueueSpecificKey, NULL);
        dispatch_queue_set_specific(_recordingQueue, kRecordingQueueSpecificKey, kRecordingQueueSpecificKey, NULL);

        _recordingState = HJRecordingStateIdle;
        _recordingActive = NO;
        _recordingStarting = NO;
        _isCapturing = NO;
        _videoWidth = 1280;
        _videoHeight = 720;
        _hasWrittenFirstVideoFrame = NO;
        _recordingStartTime = kCMTimeInvalid;
        _recordingTargetResolution = HeyJoeRecordingResolution1080p;
        _encodedFrameCount = 0;
        _audioFrameCount = 0;

        // Cache device orientation — avoids dispatch_sync to main queue at 30fps
        _cachedDeviceOrientation = UIDeviceOrientationPortrait;
        // AUDIO SESSION INTERRUPTIONS (incoming phone call, Siri, other apps).
        // Without these the session is left in the interrupter's configuration and
        // every later take records through it — see _handleAudioInterruption.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_handleAudioInterruption:)
                                                     name:AVAudioSessionInterruptionNotification
                                                   object:[AVAudioSession sharedInstance]];

        // ROUTE CHANGES. The capture audio input binds to whatever the route was at
        // the moment it was added. WebRTC settles the session AFTER our camera comes
        // up (and again on every headset/Bluetooth change), so an input added early
        // ends up bound to a route that is no longer live and delivers pure zeros.
        // Re-binding on each route change keeps it correct BEFORE the operator hits
        // record -- doing it at record time works too, but costs the first ~2s of a
        // take while the session reconfigures.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_handleRouteChange:)
                                                     name:AVAudioSessionRouteChangeNotification
                                                   object:[AVAudioSession sharedInstance]];

        [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(deviceOrientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];

        // Stop recording gracefully on memory pressure
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleMemoryWarning:)
                                                     name:UIApplicationDidReceiveMemoryWarningNotification
                                                   object:nil];

        // Set as shared instance
        [HeyJoeVideoCapturer setSharedInstance:self];

        NSLog(@"[HeyJoeCapturer] Initialized with 4-queue architecture (captureQueue + recordingQueue + videoOutput + audioOutput)");
    }
    return self;
}

- (void)updateDelegate:(id<RTCVideoCapturerDelegate>)delegate {
    if (self.isCapturing) {
        NSLog(@"WARNING: updateDelegate called while still capturing — call stopCapture first");
    }
    // RTCVideoCapturer stores the delegate as a weak reference — thread-safe assignment
    self.delegate = delegate;
    NSLog(@"[HeyJoeCapturer] Delegate updated for new WebRTC session");
}

- (void)dealloc {
    // Capture session teardown — use queue-specific key to avoid deadlock if last
    // retain was released from within captureQueue itself
    void (^captureCleanup)(void) = ^{
        if (self.captureSession && self.captureSession.isRunning) {
            [self.captureSession stopRunning];
        }
    };
    if (dispatch_get_specific(kCaptureQueueSpecificKey)) {
        captureCleanup();
    } else if (self.captureQueue) {
        dispatch_sync(self.captureQueue, captureCleanup);
    }

    // Recording teardown — same pattern
    void (^recordingCleanup)(void) = ^{
        self.recordingActive = NO;
        self.recordingStarting = NO;
        self.recordingState = HJRecordingStateIdle;
        if (self.assetWriter) {
            [self.assetWriter cancelWriting];
        }
        self.pixelBufferAdaptor = nil;
        if (self.scaleBufferPool) {
            CVPixelBufferPoolRelease(self.scaleBufferPool);
            self.scaleBufferPool = NULL;
        }
    };
    if (dispatch_get_specific(kRecordingQueueSpecificKey)) {
        recordingCleanup();
    } else if (self.recordingQueue) {
        dispatch_sync(self.recordingQueue, recordingCleanup);
    }

    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[UIDevice currentDevice] endGeneratingDeviceOrientationNotifications];

    if (_sharedInstance == self) {
        _sharedInstance = nil;
    }
    NSLog(@"[HeyJoeCapturer] Deallocated");
}

#pragma mark - Audio Session Interruptions

/// An incoming phone call (or Siri, or another app) takes the audio hardware and
/// reconfigures AVAudioSession for ITS purpose. iOS posts this notification; until
/// 2026-09-17 nothing in this app listened, with two consequences:
///
///   1. The take in progress kept recording through a seized/!reconfigured mic.
///   2. When the interruption ended the session was never restored, so EVERY
///      SUBSEQUENT TAKE recorded band-limited (~2.5 kHz) audio while still
///      reporting 48 kHz. Joe lost most of a session to this.
///
/// ⚠️ RESTARTING THE RECORDING DOES NOT FIX IT, which is the non-obvious part and
/// the reason this has to rebuild the capture input rather than just re-activate
/// the session: the AVCaptureSession's audio input is created ONCE during setup and
/// never re-added, so a take started after the call still feeds from the input that
/// was captured in the degraded state. Removing and re-adding it forces
/// AVFoundation to renegotiate the format against the restored session.
- (void)_handleRouteChange:(NSNotification *)notification {
    NSUInteger reason = [notification.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    // Ignore the no-op reasons; everything else can move the input device.
    if (reason == AVAudioSessionRouteChangeReasonCategoryChange) {
        return;
    }
    AVAudioSessionPortDescription *inPort =
        [AVAudioSession sharedInstance].currentRoute.inputs.firstObject;
    NSLog(@"[HeyJoeCapturer] Route changed (reason=%lu) -> input type=%@; re-binding capture audio",
          (unsigned long)reason, inPort.portType ?: @"(none)");
    [self _rebuildAudioInput];
}

- (void)_handleAudioInterruption:(NSNotification *)notification {
    NSUInteger type = [notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];

    if (type == AVAudioSessionInterruptionTypeBegan) {
        NSLog(@"[HeyJoeCapturer] Audio session INTERRUPTED (phone call / Siri / other app)");
        if (self.recordingActive) {
            // A take that continues through an interruption has a hole in its audio
            // at best and is silent from here at worst. Stop it while it is still
            // obvious why, rather than discovering it in review.
            dispatch_async(self.recordingQueue, ^{
                if (self.recordingState == HJRecordingStateRecording) {
                    [self _failRecordingForAudio:@"an incoming call interrupted the audio"];
                }
            });
        }
        return;
    }

    if (type == AVAudioSessionInterruptionTypeEnded) {
        NSUInteger opts = [notification.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        NSLog(@"[HeyJoeCapturer] Audio session interruption ENDED (shouldResume=%d)",
              (opts & AVAudioSessionInterruptionOptionShouldResume) ? 1 : 0);
        [self _rebuildAudioInput];
        return;
    }
}

/// Remove and re-add the capture session's audio input so its format is renegotiated
/// against the current (post-interruption) audio session. Runs on captureQueue,
/// which owns the session.
- (void)_rebuildAudioInput {
    dispatch_async(self.captureQueue, ^{
        if (!self.captureSession) {
            return;
        }

        AVAudioSession *sess = [AVAudioSession sharedInstance];
        NSError *actErr = nil;
        [sess setActive:YES error:&actErr];
        if (actErr) {
            NSLog(@"[HeyJoeCapturer] Could not reactivate audio session: %@", actErr.localizedDescription);
        }

        AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        if (!audioDevice) {
            NSLog(@"[HeyJoeCapturer] No audio device while rebuilding input");
            return;
        }

        NSError *inErr = nil;
        AVCaptureDeviceInput *fresh = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&inErr];
        if (!fresh || inErr) {
            NSLog(@"[HeyJoeCapturer] Could not create fresh audio input: %@", inErr.localizedDescription);
            return;
        }

        [self.captureSession beginConfiguration];
        if (self.audioInput) {
            [self.captureSession removeInput:self.audioInput];
        }
        if ([self.captureSession canAddInput:fresh]) {
            [self.captureSession addInput:fresh];
            self.audioInput = fresh;
            NSLog(@"[HeyJoeCapturer] Audio input rebuilt after interruption | session: cat=%@ mode=%@ hwRate=%.0f",
                  sess.category, sess.mode, sess.sampleRate);
        } else {
            // Put the old one back rather than leaving the session with no audio.
            if (self.audioInput && [self.captureSession canAddInput:self.audioInput]) {
                [self.captureSession addInput:self.audioInput];
            }
            NSLog(@"[HeyJoeCapturer] Could not add fresh audio input — restored previous");
        }
        [self.captureSession commitConfiguration];
    });
}

#pragma mark - Orientation Handling

/// Overridden so the atomically-readable camera position tracks EVERY assignment of
/// videoInput (initial setup, camera flip, teardown) without three call sites to keep
/// in step.
- (void)setVideoInput:(AVCaptureDeviceInput *)videoInput {
    _videoInput = videoInput;
    self.cachedCameraPosition = videoInput ? videoInput.device.position
                                           : AVCaptureDevicePositionUnspecified;
}

- (void)deviceOrientationDidChange:(NSNotification *)notification {
    UIDeviceOrientation o = [UIDevice currentDevice].orientation;

    // Ignore FaceUp / FaceDown / Unknown and KEEP THE LAST REAL ORIENTATION. These fire
    // whenever the phone is laid flat or tilted, and treating them as portrait (the old
    // `default:` fallthrough below) silently re-framed video that was shot in landscape.
    // Apple's own RTCCameraVideoCapturer ignores them for the same reason.
    if (!UIDeviceOrientationIsPortrait(o) && !UIDeviceOrientationIsLandscape(o)) {
        return;
    }
    self.cachedDeviceOrientation = o;
}

- (void)handleMemoryWarning:(NSNotification *)notification {
    NSLog(@"[HeyJoeCapturer] MEMORY WARNING received");
    if (self.recordingActive) {
        NSLog(@"[HeyJoeCapturer] Stopping recording due to memory pressure");
        dispatch_async(self.recordingQueue, ^{
            if (self.recordingState == HJRecordingStateRecording) {
                self.lastRecordingFailurePoint = @"memoryWarning";
                [self _failRecordingWithError:[NSError errorWithDomain:@"HeyJoeCapturer" code:20
                    userInfo:@{NSLocalizedDescriptionKey: @"Recording stopped due to low memory"}]];
            }
        });
    }
}

- (UIDeviceOrientation)currentDeviceOrientation {
    return self.cachedDeviceOrientation;
}

- (RTCVideoRotation)rtcVideoRotationForCurrentDeviceOrientation {
    UIDeviceOrientation deviceOrientation = [self currentDeviceOrientation];
    BOOL front = (self.cachedCameraPosition == AVCaptureDevicePositionFront);

    switch (deviceOrientation) {
        case UIDeviceOrientationPortrait:
            return RTCVideoRotation_0;
        case UIDeviceOrientationPortraitUpsideDown:
            return RTCVideoRotation_180;
        // FRONT CAMERA IS 180 OUT IN LANDSCAPE WITHOUT THIS TERM. A horizontal mirror
        // conjugates rotation to its negative (mirror.rotate(t) == rotate(-t).mirror), so
        // 90 <-> 270 while 0 and 180 are unaffected. These constants were correct only
        // while the front camera was mirrored AT CAPTURE; that mirroring was removed on
        // 2026-08-23 (it was baking flips into recordings), which left the two landscape
        // cases inverted for the front camera only. Apple's RTCCameraVideoCapturer carries
        // the equivalent front/back term.
        case UIDeviceOrientationLandscapeLeft:
            return front ? RTCVideoRotation_90 : RTCVideoRotation_270;
        case UIDeviceOrientationLandscapeRight:
            return front ? RTCVideoRotation_270 : RTCVideoRotation_90;
        default:
            return RTCVideoRotation_0;
    }
}

- (CGAffineTransform)videoTransformForCurrentDeviceOrientation {
    UIDeviceOrientation deviceOrientation = [self currentDeviceOrientation];
    BOOL front = (self.cachedCameraPosition == AVCaptureDevicePositionFront);

    switch (deviceOrientation) {
        case UIDeviceOrientationPortrait:
            return CGAffineTransformIdentity;
        case UIDeviceOrientationPortraitUpsideDown:
            return CGAffineTransformMakeRotation(M_PI);
        // Same front/back term as the WebRTC path above — without it, landscape
        // self-tapes on the front camera were written upside down.
        case UIDeviceOrientationLandscapeLeft:
            return CGAffineTransformMakeRotation(front ? M_PI_2 : -M_PI_2);
        case UIDeviceOrientationLandscapeRight:
            return CGAffineTransformMakeRotation(front ? -M_PI_2 : M_PI_2);
        default:
            return CGAffineTransformIdentity;
    }
}

#pragma mark - Capture Control

- (void)startCaptureWithDevice:(AVCaptureDevice *)device
                        format:(AVCaptureDeviceFormat *)format
                           fps:(NSInteger)fps
             completionHandler:(void (^)(NSError *))completionHandler {

    dispatch_async(self.captureQueue, ^{
        if (self.isCapturing) {
            NSLog(@"[HeyJoeCapturer] Already capturing, ignoring start request");
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(nil);
                });
            }
            return;
        }

        // Increment generation so any in-flight teardown from a previous stop
        // won't destroy this new session
        self.captureGeneration++;

        NSError *error = nil;

        // Create capture session
        self.captureSession = [[AVCaptureSession alloc] init];
        // HeyJoe (2026-10-09): NEVER let this capture session reconfigure the app's shared
        // AVAudioSession. The call (WebRTC) owns that session; with the default YES,
        // AVFoundation re-categorises it every time the camera starts -- i.e. on every
        // room switch, at the exact moment the call's audio is being (re)started -- and
        // again whenever _rebuildAudioInput re-adds the mic. That restarts the call's
        // audio unit mid-call: "works, then lags, then drops out" after a lobby->main pull.
        // The call's PlayAndRecord category already permits our microphone input, so
        // recording audio is unaffected.
        self.captureSession.automaticallyConfiguresApplicationAudioSession = NO;
        [self.captureSession beginConfiguration];

        // Add video input
        self.videoInput = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
        if (error || !self.videoInput) {
            [self.captureSession commitConfiguration];
            NSLog(@"[HeyJoeCapturer] Failed to create video input: %@", error);
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(error ?: [NSError errorWithDomain:@"HeyJoeCapturer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Failed to create video input"}]);
                });
            }
            return;
        }

        if ([self.captureSession canAddInput:self.videoInput]) {
            [self.captureSession addInput:self.videoInput];
        } else {
            [self.captureSession commitConfiguration];
            NSLog(@"[HeyJoeCapturer] Cannot add video input to session");
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler([NSError errorWithDomain:@"HeyJoeCapturer" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Cannot add video input"}]);
                });
            }
            return;
        }

        // Configure camera format and frame rate
        [self _configureDevice:device format:format fps:fps];

        // Add audio input for recording
        AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        if (audioDevice) {
            NSError *audioError = nil;
            self.audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&audioError];
            if (self.audioInput && [self.captureSession canAddInput:self.audioInput]) {
                [self.captureSession addInput:self.audioInput];
                NSLog(@"[HeyJoeCapturer] Audio input added");
            }
        }

        // Add video data output — delivered on videoOutputQueue
        self.videoDataOutput = [[AVCaptureVideoDataOutput alloc] init];
        self.videoDataOutput.alwaysDiscardsLateVideoFrames = YES;
        self.videoDataOutput.videoSettings = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        };
        [self.videoDataOutput setSampleBufferDelegate:self queue:self.videoOutputQueue];

        if ([self.captureSession canAddOutput:self.videoDataOutput]) {
            [self.captureSession addOutput:self.videoDataOutput];
            [self _applyVideoConnectionSettingsForDevice:device];
        } else {
            NSLog(@"[HeyJoeCapturer] Cannot add video data output");
        }

        // Add audio data output — delivered on audioOutputQueue
        self.audioDataOutput = [[AVCaptureAudioDataOutput alloc] init];
        [self.audioDataOutput setSampleBufferDelegate:self queue:self.audioOutputQueue];

        if ([self.captureSession canAddOutput:self.audioDataOutput]) {
            [self.captureSession addOutput:self.audioDataOutput];
            NSLog(@"[HeyJoeCapturer] Audio data output added for recording");
        } else {
            NSLog(@"[HeyJoeCapturer] Cannot add audio data output");
        }

        [self.captureSession commitConfiguration];

        // Start the session
        [self.captureSession startRunning];
        self.isCapturing = YES;

        NSLog(@"[HeyJoeCapturer] Capture session started at %dx%d", self.videoWidth, self.videoHeight);

        // WebRTC finishes configuring the shared session a beat after our camera
        // starts, so the input added during setup is bound to the pre-WebRTC route.
        // Re-bind once things have settled; by record time the mic is already live.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self _rebuildAudioInput];
        });

        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(nil);
            });
        }
    });
}

/// Must be called on captureQueue. Locks the device and applies format, frame rate,
/// focus/exposure, and the wide-lens zoom baseline. Updates videoWidth/videoHeight.
- (void)_configureDevice:(AVCaptureDevice *)device
                  format:(AVCaptureDeviceFormat *)format
                     fps:(NSInteger)fps {
    NSError *error = nil;

    if ([device lockForConfiguration:&error]) {
        device.activeFormat = format;

        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        self.videoWidth = dims.width;
        self.videoHeight = dims.height;

        CMTime frameDuration = CMTimeMake(1, (int32_t)fps);
        device.activeVideoMinFrameDuration = frameDuration;
        device.activeVideoMaxFrameDuration = frameDuration;

        if ([device isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) {
            device.focusMode = AVCaptureFocusModeContinuousAutoFocus;
        }
        if ([device isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure]) {
            device.exposureMode = AVCaptureExposureModeContinuousAutoExposure;
        }

        // On a virtual multi-camera that includes the ultra-wide (e.g. the triple
        // camera), videoZoomFactor 1.0 is the ULTRA-WIDE (0.5x) lens — so without
        // this the preview would open zoomed out. Start at the wide lens so the
        // talent sees a normal 1x framing; zoom then ramps up toward the telephoto.
        if (@available(iOS 13.0, *)) {
            NSArray<AVCaptureDevice *> *constituents = device.constituentDevices;
            NSArray<NSNumber *> *switchOver = device.virtualDeviceSwitchOverVideoZoomFactors;
            if (constituents.count > 1) {
                NSInteger wideIndex = -1;
                for (NSInteger i = 0; i < (NSInteger)constituents.count; i++) {
                    if ([constituents[i].deviceType isEqualToString:AVCaptureDeviceTypeBuiltInWideAngleCamera]) {
                        wideIndex = i;
                        break;
                    }
                }
                if (wideIndex > 0 && (NSInteger)switchOver.count >= wideIndex) {
                    CGFloat wideBase = [switchOver[wideIndex - 1] doubleValue];
                    device.videoZoomFactor = MAX(device.minAvailableVideoZoomFactor,
                                                 MIN(wideBase, device.maxAvailableVideoZoomFactor));
                    NSLog(@"[HeyJoeCapturer] Initial zoom set to wide base %.2f (virtual multi-camera)", wideBase);
                }
            }
        }

        [device unlockForConfiguration];
        NSLog(@"[HeyJoeCapturer] Camera configured: %dx%d @ %ldfps", self.videoWidth, self.videoHeight, (long)fps);

        // Log optical-zoom capability for the chosen device/format. If switch-over
        // factors are empty on the back camera, the selected format collapsed the
        // virtual device to a single lens — zoom would be digital-only and the
        // format chooser needs revisiting for this device.
        if (@available(iOS 13.0, *)) {
            NSArray<NSNumber *> *switchOver = device.virtualDeviceSwitchOverVideoZoomFactors;
            NSLog(@"[HeyJoeCapturer] Device %@ — constituents: %lu, switch-over zoom factors: %@, maxZoom: %.2f",
                  device.localizedName,
                  (unsigned long)device.constituentDevices.count,
                  switchOver,
                  device.maxAvailableVideoZoomFactor);
        }
    } else {
        NSLog(@"[HeyJoeCapturer] Could not lock camera for configuration: %@", error);
    }
}

/// Must be called on captureQueue with videoDataOutput attached to the session.
/// Removing/re-adding inputs creates a fresh AVCaptureConnection, so this must be
/// re-applied after every input swap, not just at session setup.
- (void)_applyVideoConnectionSettingsForDevice:(AVCaptureDevice *)device {
    // `device` is retained in the signature (callers pass the active device and future
    // per-device connection tweaks belong here) but is unused since capture-level mirroring
    // was removed.
    (void)device;

    AVCaptureConnection *videoConnection = [self.videoDataOutput connectionWithMediaType:AVMediaTypeVideo];
    if (!videoConnection) {
        return;
    }

    if ([videoConnection isVideoOrientationSupported]) {
        videoConnection.videoOrientation = AVCaptureVideoOrientationPortrait;
    }
    // DO NOT mirror the capture connection.
    //
    // This output feeds BOTH the AVAssetWriter (the local recording) and
    // didOutputSampleBuffer -> RTCVideoFrame (the live WebRTC stream), so setting
    // videoMirrored here bakes the flip into the actual pixels: every front-camera take was
    // written mirrored AND every remote participant saw the talent mirrored. Invisible on
    // faces, but it reverses any text, slate, logo or signage in frame. Reported 2026-08-22;
    // rear-camera takes were unaffected, which matches the front-camera guard that used to
    // be here.
    //
    // Selfie-style preview mirroring is a RENDER concern and is already handled correctly in
    // the view layer: Video.tsx passes `mirror` to RTCView (RTCVideoViewManager.m), which
    // flips at draw time without touching the frame data. Local preview therefore looks
    // exactly the same after this change.

    // Smooth out handheld shake with the low-latency stabilizer only. The
    // cinematic modes buffer frames inside the capture pipeline and add
    // 1-2s of glass-to-glass delay — unacceptable on a live call. Standard
    // costs roughly one frame. If the active format doesn't support it,
    // this is silently ignored and activeVideoStabilizationMode stays Off.
    if (videoConnection.supportsVideoStabilization) {
        videoConnection.preferredVideoStabilizationMode = AVCaptureVideoStabilizationModeStandard;
        NSLog(@"[HeyJoeCapturer] Video stabilization requested (mode=%ld), active=%ld",
              (long)videoConnection.preferredVideoStabilizationMode,
              (long)videoConnection.activeVideoStabilizationMode);
    }
}

- (void)switchCaptureToDevice:(AVCaptureDevice *)device
                       format:(AVCaptureDeviceFormat *)format
                          fps:(NSInteger)fps
            completionHandler:(void (^)(NSError *))completionHandler {

    dispatch_async(self.captureQueue, ^{
        if (!self.isCapturing || !self.captureSession) {
            NSLog(@"[HeyJoeCapturer] switchCaptureToDevice: no running session");
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler([NSError errorWithDomain:@"HeyJoeCapturer" code:30
                        userInfo:@{NSLocalizedDescriptionKey: @"No running capture session to switch"}]);
                });
            }
            return;
        }

        NSError *inputError = nil;
        AVCaptureDeviceInput *newInput = [AVCaptureDeviceInput deviceInputWithDevice:device error:&inputError];
        if (!newInput) {
            NSLog(@"[HeyJoeCapturer] switchCaptureToDevice: failed to create input: %@", inputError);
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(inputError ?: [NSError errorWithDomain:@"HeyJoeCapturer" code:31
                        userInfo:@{NSLocalizedDescriptionKey: @"Failed to create input for new camera"}]);
                });
            }
            return;
        }

        AVCaptureDeviceInput *oldInput = self.videoInput;

        [self.captureSession beginConfiguration];

        if (oldInput) {
            [self.captureSession removeInput:oldInput];
        }

        if ([self.captureSession canAddInput:newInput]) {
            [self.captureSession addInput:newInput];
            self.videoInput = newInput;
        } else {
            // Restore the old input so the session keeps producing frames instead of
            // going black — the caller falls back to a full stop/start.
            if (oldInput && [self.captureSession canAddInput:oldInput]) {
                [self.captureSession addInput:oldInput];
            }
            [self.captureSession commitConfiguration];
            NSLog(@"[HeyJoeCapturer] switchCaptureToDevice: cannot add input for %@ — old input restored", device.localizedName);
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler([NSError errorWithDomain:@"HeyJoeCapturer" code:32
                        userInfo:@{NSLocalizedDescriptionKey: @"Cannot add input for new camera"}]);
                });
            }
            return;
        }

        [self _configureDevice:device format:format fps:fps];
        [self _applyVideoConnectionSettingsForDevice:device];

        [self.captureSession commitConfiguration];

        NSLog(@"[HeyJoeCapturer] Switched camera in-place to %@ (%dx%d) — recordingActive=%d",
              device.localizedName, self.videoWidth, self.videoHeight, self.recordingActive);

        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(nil);
            });
        }
    });
}

- (void)stopCaptureWithCompletionHandler:(void (^)(void))completionHandler {
    NSLog(@"[HeyJoeCapturer] stopCaptureWithCompletionHandler: isCapturing=%d, recordingActive=%d, recordingStarting=%d",
          self.isCapturing, self.recordingActive, self.recordingStarting);
    dispatch_async(self.captureQueue, ^{
        if (!self.isCapturing) {
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler();
                });
            }
            return;
        }

        // Set isCapturing to NO immediately — callback queues will early-return
        self.isCapturing = NO;

        // Capture the current generation so the deferred teardown won't destroy
        // a session that was created by a subsequent startCapture call
        NSUInteger generationAtStop = self.captureGeneration;

        // Always dispatch to recordingQueue to check if ANY recording work is pending.
        // We can't rely solely on recordingActive because it's NO during Starting state
        // (before the first frame sets up compression). recordingState is queue-confined
        // to recordingQueue, so we must check it there.
        dispatch_async(self.recordingQueue, ^{
            if (self.recordingState != HJRecordingStateIdle) {
                // Recording in some state — stop it first, then stop capture in completion
                NSLog(@"[HeyJoeCapturer] Recording state=%ld during capture stop — stopping recording first",
                      (long)self.recordingState);
                [self _stopRecordingInternalWithCompletionHandler:^(NSURL *url, NSError *error) {
                    // Recording stopped, now notify JS of interruption and stop capture.
                    // Pass the finalized file path (when one exists) so JS can keep the
                    // partial segment instead of stranding it on disk.
                    NSMutableDictionary *interruptInfo = [NSMutableDictionary dictionary];
                    if (url) {
                        interruptInfo[@"filePath"] = url.path;
                    }
                    if (error) {
                        interruptInfo[@"error"] = error.localizedDescription ?: @"Unknown error";
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [[NSNotificationCenter defaultCenter]
                            postNotificationName:@"HeyJoeRecordingInterruptedDuringCaptureStop"
                            object:nil
                            userInfo:interruptInfo];
                    });

                    // Now stop the capture session on captureQueue
                    dispatch_async(self.captureQueue, ^{
                        [self _teardownCaptureSessionForGeneration:generationAtStop];
                        if (completionHandler) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                completionHandler();
                            });
                        }
                    });
                }];
            } else {
                // No recording — just tear down capture on captureQueue
                dispatch_async(self.captureQueue, ^{
                    [self _teardownCaptureSessionForGeneration:generationAtStop];
                    if (completionHandler) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            completionHandler();
                        });
                    }
                });
            }
        });
    });
}

/// Must be called on captureQueue.
/// Checks generation counter to avoid destroying a session created by a newer startCapture.
- (void)_teardownCaptureSessionForGeneration:(NSUInteger)generation {
    if (generation != self.captureGeneration) {
        NSLog(@"[HeyJoeCapturer] Skipping stale teardown (gen %lu vs current %lu) — a new session was started",
              (unsigned long)generation, (unsigned long)self.captureGeneration);
        return;
    }
    if (self.captureSession && self.captureSession.isRunning) {
        [self.captureSession stopRunning];
    }
    self.captureSession = nil;
    self.videoInput = nil;
    self.audioInput = nil;
    self.videoDataOutput = nil;
    self.audioDataOutput = nil;
    NSLog(@"[HeyJoeCapturer] Capture session stopped and torn down (gen %lu)", (unsigned long)generation);
}

#pragma mark - Recording Control

- (BOOL)_setupAssetWriterWithWidth:(int)width height:(int)height bitrate:(int)bitrate {
    // Must be called on recordingQueue

    NSLog(@"[HeyJoeCapturer] _setupAssetWriterWithWidth: %dx%d @ %d Mbps H.264, URL=%@",
          width, height, bitrate / 1000000, self.recordingURL.path);

    NSError *error = nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:self.recordingURL.path]) {
        NSLog(@"[HeyJoeCapturer] WARNING: File already exists at recording URL during deferred setup - deleting");
        [fm removeItemAtURL:self.recordingURL error:nil];
    }

    self.assetWriter = [[AVAssetWriter alloc] initWithURL:self.recordingURL
                                                 fileType:AVFileTypeQuickTimeMovie
                                                    error:&error];
    if (error) {
        NSLog(@"[HeyJoeCapturer] RECORDING FAILURE at assetWriterCreate: domain=%@ code=%ld desc=%@ underlying=%@",
              error.domain, (long)error.code, error.localizedDescription, error.userInfo[NSUnderlyingErrorKey]);
        self.lastRecordingFailurePoint = @"assetWriterCreate";
        return NO;
    }

    // H.264 output settings — more reliable than HEVC for repeated start/stop cycles.
    // The hardware HEVC encoder can malfunction (-12780) after room transitions
    // tear down and recreate the capture pipeline. H.264 is robust against this.
    NSDictionary *videoSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(width),
        AVVideoHeightKey: @(height),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bitrate),
            AVVideoMaxKeyFrameIntervalKey: @(60),
            AVVideoExpectedSourceFrameRateKey: @(30),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
        }
    };

    self.videoWriterInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                              outputSettings:videoSettings];
    self.videoWriterInput.expectsMediaDataInRealTime = YES;

    CGAffineTransform videoTransform = [self videoTransformForCurrentDeviceOrientation];
    self.videoWriterInput.transform = videoTransform;
    NSLog(@"[HeyJoeCapturer] Video writer transform set for device orientation");

    // Create pixel buffer adaptor — only declare pixel format, not dimensions.
    // Callers scale pixel buffers to match output dimensions via vImage before
    // appending, so the adaptor's pool doesn't need dimension constraints.
    NSDictionary *sourcePixelBufferAttributes = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    self.pixelBufferAdaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:self.videoWriterInput
                                   sourcePixelBufferAttributes:sourcePixelBufferAttributes];

    // Audio output settings — hardcoded stereo 48kHz.
    // iOS WebRTC always provides 48kHz audio. Multi-mic arrays give 4 channels,
    // single-mic gives 1 channel — AAC handles both 4→2 downmix and 1→2 upmix.
    // Hardcoding avoids a race condition where the audio format detection code
    // hasn't run yet when the writer is configured (video frame arrives first).
    int outSampleRate = 48000;
    int outChannels = 2;
    int audioBitrate = 128000;

    AudioChannelLayout acl;
    memset(&acl, 0, sizeof(acl));
    acl.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;

    NSDictionary *audioSettings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @(outSampleRate),
        AVNumberOfChannelsKey: @(outChannels),
        AVEncoderBitRateKey: @(audioBitrate),
        AVChannelLayoutKey: [NSData dataWithBytes:&acl length:sizeof(acl)]
    };

    NSLog(@"[HeyJoeCapturer] Audio settings: %dHz %dch stereo AAC @ %dkbps",
          outSampleRate, outChannels, audioBitrate / 1000);

    self.audioWriterInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                               outputSettings:audioSettings];
    self.audioWriterInput.expectsMediaDataInRealTime = YES;

    if ([self.assetWriter canAddInput:self.videoWriterInput]) {
        [self.assetWriter addInput:self.videoWriterInput];
    } else {
        NSLog(@"[HeyJoeCapturer] Cannot add video writer input - canAddInput returned NO, error=%@", self.assetWriter.error);
        self.lastRecordingFailurePoint = @"videoInputAdd";
        [self.assetWriter cancelWriting];
        self.assetWriter = nil;
        self.pixelBufferAdaptor = nil;
        return NO;
    }

    if ([self.assetWriter canAddInput:self.audioWriterInput]) {
        [self.assetWriter addInput:self.audioWriterInput];
        self.audioWriterInputAdded = YES;
    } else {
        NSLog(@"[HeyJoeCapturer] Cannot add audio writer input — continuing without audio");
        self.audioWriterInputAdded = NO;
    }

    NSLog(@"[HeyJoeCapturer] Asset writer created: video=added (H.264 %dx%d), audio=%s, URL=%@",
          width, height,
          self.audioWriterInputAdded ? "added" : "NO",
          self.recordingURL.path);
    return YES;
}

/// Downmixes a multi-channel interleaved PCM sample buffer to stereo by extracting
/// the first 2 channels. Returns NULL if already ≤2ch or on error.
/// Caller must CFRelease the returned buffer.
- (CMSampleBufferRef)_stereoBufferFromMultiChannel:(CMSampleBufferRef)sampleBuffer {
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
    const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    if (!asbd || asbd->mChannelsPerFrame <= 2) return NULL;

    UInt32 bytesPerSample = asbd->mBitsPerChannel / 8;
    UInt32 inBPF = bytesPerSample * asbd->mChannelsPerFrame;
    UInt32 outBPF = bytesPerSample * 2;
    CMItemCount numFrames = CMSampleBufferGetNumSamples(sampleBuffer);
    size_t outLen = (size_t)numFrames * outBPF;

    CMBlockBufferRef srcBlock = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!srcBlock) return NULL;
    size_t srcLen;
    char *srcPtr;
    if (CMBlockBufferGetDataPointer(srcBlock, 0, NULL, &srcLen, &srcPtr) != noErr) return NULL;

    // Take first 2 channels from each interleaved frame
    void *outData = malloc(outLen);
    if (!outData) return NULL;
    for (CMItemCount i = 0; i < numFrames; i++) {
        memcpy((uint8_t *)outData + i * outBPF,
               (uint8_t *)srcPtr + i * inBPF, outBPF);
    }

    // Wrap in CMBlockBuffer (kCFAllocatorMalloc will free outData)
    CMBlockBufferRef outBlock = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, outData, outLen,
        kCFAllocatorMalloc, NULL, 0, outLen, 0, &outBlock);
    if (st != noErr) { free(outData); return NULL; }

    // Stereo format description
    AudioStreamBasicDescription stereoASBD = *asbd;
    stereoASBD.mChannelsPerFrame = 2;
    stereoASBD.mBytesPerFrame = outBPF;
    stereoASBD.mBytesPerPacket = outBPF;

    AudioChannelLayout acl;
    memset(&acl, 0, sizeof(acl));
    acl.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;

    CMAudioFormatDescriptionRef stereoFmt = NULL;
    st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &stereoASBD,
                                        sizeof(acl), &acl, 0, NULL, NULL, &stereoFmt);
    if (st != noErr) { CFRelease(outBlock); return NULL; }

    // New sample buffer
    CMSampleTimingInfo timing;
    CMSampleBufferGetSampleTimingInfo(sampleBuffer, 0, &timing);

    CMSampleBufferRef stereoBuf = NULL;
    st = CMAudioSampleBufferCreateWithPacketDescriptions(
        kCFAllocatorDefault, outBlock, true, NULL, NULL,
        stereoFmt, numFrames, timing.presentationTimeStamp, NULL, &stereoBuf);

    CFRelease(outBlock);
    CFRelease(stereoFmt);
    return (st == noErr) ? stereoBuf : NULL;
}

/// Must be called on recordingQueue. Handles audio sample from audioOutputQueue.
/// Returns a human-readable reason the CURRENT audio capture path is unfit to
/// record, or nil if it looks fine.
///
/// WHY THIS EXISTS (2026-09-17): a session produced takes whose audio track was
/// band-limited to ~2.5 kHz — present, but unusable, and undetectable until the
/// footage was reviewed. Nothing in this file had ever inspected the audio path;
/// it wrote whatever arrived.
///
/// ⚠️ A SAMPLE-RATE CHECK ALONE IS NOT ENOUGH. When AVAudioSession is in a
/// voice-chat mode, iOS applies voice processing that band-limits the signal
/// while still REPORTING 44.1/48 kHz. That is why the bad takes looked normal by
/// every number we had. The mode is the thing that actually predicts the damage.
- (NSString *)_audioPathProblemReason {
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    double hwRate = sess.sampleRate;

    // ⛔ DO NOT CHECK FOR VoiceChat / VideoChat MODE HERE. It was tried on
    // 2026-09-17 and it is WRONG: WebRTC puts the session in VoiceChat mode for
    // EVERY call, so the check fired on a perfectly healthy take and would have
    // stopped every recording made during a meeting. It also disproves the theory
    // behind it — if voice-chat mode caused the band-limited audio, two years of
    // recordings would have been broken.
    //
    // The real failure is the capture AUDIO INPUT dying (typically after a phone
    // call), which shows up as audio buffers ARRIVING FAR BELOW THE EXPECTED RATE
    // — see the delivery-rate check in the video path. Not as a session mode.
    // ⛔ DO NOT CHECK THE SESSION SAMPLE RATE HERE EITHER. Tried 2026-09-17,
    // reverted 2026-09-18: WebRTC's voice-processing audio unit runs the shared
    // AVAudioSession at 16 kHz for the DURATION OF EVERY CALL, so a `< 32000`
    // threshold tripped on the first audio buffer of every take and stopped all
    // recording (~56ms in, "microphone rate dropped to 16000 Hz"). That rate is a
    // consequence of the very VoiceChat mode the note above says not to test —
    // same trap, different symptom. The rate is normal; it is not evidence.
    //
    // The delivery-rate check in the video path is the detector that actually
    // catches the 2026-09-17 failure. Leave the diagnosis to it.
    (void)hwRate;
    return nil;
}

/// Stop the take and tell JS why. Called for both degraded and absent audio.
- (void)_failRecordingForAudio:(NSString *)reason {
    NSLog(@"[HeyJoeCapturer] AUDIO GUARD TRIPPED — %@", reason);
    self.lastRecordingFailurePoint = @"audioGuard";
    [[NSNotificationCenter defaultCenter] postNotificationName:@"HeyJoeBadAudioDetected"
                                                        object:nil
                                                      userInfo:@{ @"reason": reason ?: @"unknown" }];
    [self _failRecordingWithError:[NSError errorWithDomain:@"HeyJoeCapturer" code:30
        userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Recording stopped — %@", reason] }]];
}

- (void)_handleAudioSample:(CMSampleBufferRef)sampleBuffer {
    if (self.recordingState != HJRecordingStateRecording) {
        CFRelease(sampleBuffer);
        return;
    }

    if (!self.hasWrittenFirstVideoFrame) {
        CFRelease(sampleBuffer);
        return;
    }

    // Drop audio samples with PTS before the recording session start time.
    CMTime audioPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (CMTIME_IS_VALID(self.recordingStartTime) &&
        CMTimeCompare(audioPTS, self.recordingStartTime) < 0) {
        if (self.audioFrameCount == 0) {
            NSLog(@"[HeyJoeCapturer] Dropping audio sample with PTS %.3f < session start %.3f",
                  CMTimeGetSeconds(audioPTS), CMTimeGetSeconds(self.recordingStartTime));
        }
        CFRelease(sampleBuffer);
        return;
    }

    if (self.assetWriter.status == AVAssetWriterStatusWriting &&
        self.audioWriterInput.readyForMoreMediaData) {

        // Downmix >2ch to stereo. iOS mic arrays deliver 4ch but the AAC
        // encoder only supports 1-2ch. AVAssetWriterInput won't auto-downmix.
        CMSampleBufferRef stereoBuffer = [self _stereoBufferFromMultiChannel:sampleBuffer];
        CMSampleBufferRef bufferToAppend = stereoBuffer ?: sampleBuffer;

        if (self.audioFrameCount == 0) {
            CMFormatDescriptionRef inFmt = CMSampleBufferGetFormatDescription(sampleBuffer);
            CMFormatDescriptionRef outFmt = CMSampleBufferGetFormatDescription(bufferToAppend);
            const AudioStreamBasicDescription *inASBD = inFmt ? CMAudioFormatDescriptionGetStreamBasicDescription(inFmt) : NULL;
            const AudioStreamBasicDescription *outASBD = outFmt ? CMAudioFormatDescriptionGetStreamBasicDescription(outFmt) : NULL;
            AVAudioSession *sess = [AVAudioSession sharedInstance];
            NSLog(@"[HeyJoeCapturer] First audio frame: %.0fHz %uch → %uch %s | session: cat=%@ mode=%@ hwRate=%.0f",
                  inASBD ? inASBD->mSampleRate : 0,
                  inASBD ? (unsigned)inASBD->mChannelsPerFrame : 0,
                  outASBD ? (unsigned)outASBD->mChannelsPerFrame : 0,
                  stereoBuffer ? "(downmixed)" : "(passthrough)",
                  sess.category, sess.mode, sess.sampleRate);

            // Refuse to record a take we already know will be unusable.
            if (!self.audioGuardChecked) {
                self.audioGuardChecked = YES;
                // NOTE: no capture-format rate check here, for the same reason the
                // session-rate check was removed — the capture format follows the
                // voice-processed session, so in a call inASBD->mSampleRate is 16 kHz
                // on a perfectly healthy take and this tripped every recording.
                NSString *problem = [self _audioPathProblemReason];
                if (problem) {
                    if (stereoBuffer) CFRelease(stereoBuffer);
                    CFRelease(sampleBuffer);
                    [self _failRecordingForAudio:problem];
                    return;
                }
            }
        }
        // LEVEL MEASUREMENT. Buffer COUNT cannot detect the real failure: a dead
        // mic still clocks buffers at the full rate, they just carry constant DC
        // (2026-09-18 takes: 47 buffers/sec, mean == max == -91 dB). Only the
        // signal level distinguishes a silent take from a good one.
        {
            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sampleBuffer);
            size_t blen = 0; char *bptr = NULL;
            if (bb && CMBlockBufferGetDataPointer(bb, 0, NULL, &blen, &bptr) == noErr && bptr) {
                const SInt16 *pcm = (const SInt16 *)bptr;
                size_t n = blen / sizeof(SInt16);
                SInt32 peak = 0;
                for (size_t i = 0; i < n; i++) {
                    SInt32 v = pcm[i] < 0 ? -(SInt32)pcm[i] : (SInt32)pcm[i];
                    if (v > peak) peak = v;
                }
                float norm = (float)peak / 32768.0f;
                if (norm > self.audioPeakAbs) self.audioPeakAbs = norm;
            }
        }
        if (self.audioFrameCount == 140) {
            float db = self.audioPeakAbs > 0.0f ? 20.0f * log10f(self.audioPeakAbs) : -120.0f;
            NSLog(@"[HeyJoeCapturer] AUDIO LEVEL after ~3s: peak %.1f dBFS %@",
                  db, db < -80.0f ? @"<<< DEAD MIC - TAKE WILL BE SILENT" : @"(ok)");
        }
        self.audioFrameCount++;
        if (![self.audioWriterInput appendSampleBuffer:bufferToAppend]) {
            NSError *audioErr = self.assetWriter.error;
            NSLog(@"[HeyJoeCapturer] RECORDING FAILURE at audioAppend: domain=%@ code=%ld desc=%@ underlying=%@, writerStatus=%ld",
                  audioErr.domain, (long)audioErr.code, audioErr.localizedDescription,
                  audioErr.userInfo[NSUnderlyingErrorKey], (long)self.assetWriter.status);
            self.lastRecordingFailurePoint = @"audioAppend";
            if (self.assetWriter.status == AVAssetWriterStatusFailed) {
                if (stereoBuffer) CFRelease(stereoBuffer);
                CFRelease(sampleBuffer);
                [self _failRecordingWithError:audioErr];
                return;
            }
        }
        if (stereoBuffer) CFRelease(stereoBuffer);
    }

    CFRelease(sampleBuffer);
}

/// Central error handler — must be called on recordingQueue.
/// All error paths funnel through here.
- (void)_failRecordingWithError:(NSError *)error {
    // Rich error logging
    NSLog(@"[HeyJoeCapturer] RECORDING FAILURE at %@: domain=%@ code=%ld desc=%@ underlying=%@",
          self.lastRecordingFailurePoint ?: @"unknown",
          error.domain, (long)error.code, error.localizedDescription,
          error.userInfo[NSUnderlyingErrorKey]);

    // State dump at failure
    NSLog(@"[HeyJoeCapturer] State at failure: recordingState=%ld, isCapturing=%d, "
          "writerStatus=%ld, encodedFrames=%d, hasFirstVideoFrame=%d, audioAdded=%d",
          (long)self.recordingState, self.isCapturing,
          (long)(self.assetWriter ? self.assetWriter.status : -1),
          self.encodedFrameCount,
          self.hasWrittenFirstVideoFrame, self.audioWriterInputAdded);

    self.recordingActive = NO;
    self.recordingStarting = NO;
    self.recordingState = HJRecordingStateIdle;

    self.pixelBufferAdaptor = nil;
    if (self.scaleBufferPool) {
        CVPixelBufferPoolRelease(self.scaleBufferPool);
        self.scaleBufferPool = NULL;
    }

    // Cancel asset writer
    if (self.assetWriter) {
        [self.assetWriter cancelWriting];
    }

    // Clean up all recording state
    self.assetWriter = nil;
    self.videoWriterInput = nil;
    self.audioWriterInput = nil;
    self.recordingURL = nil;
    self.hasWrittenFirstVideoFrame = NO;
    self.recordingStartTime = kCMTimeInvalid;
    self.recordingSetupError = nil;

    // Call pending completion handler if any
    void (^pendingCompletion)(NSURL *, NSError *) = self.recordingCompletionHandler;
    self.recordingCompletionHandler = nil;
    if (pendingCompletion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            pendingCompletion(nil, error);
        });
    }

    // Build rich error info for JS
    NSMutableDictionary *errorInfo = [NSMutableDictionary dictionary];
    errorInfo[@"error"] = error.localizedDescription ?: @"Unknown error";
    errorInfo[@"domain"] = error.domain ?: @"unknown";
    errorInfo[@"code"] = @(error.code);
    if (error.userInfo[NSUnderlyingErrorKey]) {
        NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
        errorInfo[@"underlyingError"] = [NSString stringWithFormat:@"%@ code=%ld", underlying.domain, (long)underlying.code];
    }
    errorInfo[@"failurePoint"] = self.lastRecordingFailurePoint ?: @"unknown";

    // Notify JS
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"HeyJoeRecordingFailedMidStream"
            object:nil
            userInfo:errorInfo];
    });
}

- (void)startRecordingToURL:(NSURL *)outputURL
          completionHandler:(void (^)(NSError *))completionHandler {

    dispatch_async(self.recordingQueue, ^{
        if (!self.isCapturing) {
            NSLog(@"[HeyJoeCapturer] Cannot start recording — not capturing");
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler([NSError errorWithDomain:@"HeyJoeCapturer" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Not capturing"}]);
                });
            }
            return;
        }

        if (self.recordingState != HJRecordingStateIdle) {
            NSLog(@"[HeyJoeCapturer] Already recording (state=%ld)", (long)self.recordingState);
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler([NSError errorWithDomain:@"HeyJoeCapturer" code:4 userInfo:@{NSLocalizedDescriptionKey: @"Already recording"}]);
                });
            }
            return;
        }

        // Pre-recording cleanup: force-clean any stale resources
        self.pixelBufferAdaptor = nil;
        if (self.scaleBufferPool) {
            CVPixelBufferPoolRelease(self.scaleBufferPool);
            self.scaleBufferPool = NULL;
        }
        if (self.assetWriter) {
            NSLog(@"[HeyJoeCapturer] Cleaning up stale asset writer before new recording (status=%ld)",
                  (long)self.assetWriter.status);
            [self.assetWriter cancelWriting];
            self.assetWriter = nil;
            self.videoWriterInput = nil;
            self.audioWriterInput = nil;
        }

        // Delete existing file if present
        NSFileManager *fileManager = [NSFileManager defaultManager];
        if ([fileManager fileExistsAtPath:outputURL.path]) {
            [fileManager removeItemAtURL:outputURL error:nil];
        }

        self.recordingURL = outputURL;
        self.hasWrittenFirstVideoFrame = NO;
        self.recordingStartTime = kCMTimeInvalid;
        self.recordingSetupError = nil;
        self.encodedFrameCount = 0;
        self.audioFrameCount = 0;
        self.audioPeakAbs = 0.0f;
        self.lastRecordingFailurePoint = nil;
        self.recordingCompletionHandler = nil;

        // Transition: Idle → Starting
        self.recordingState = HJRecordingStateStarting;
        self.recordingStarting = YES;
        // recordingActive stays NO until we actually transition to Recording
        // (after compression session is set up on first frame dispatch)

        // MIC HANDOVER (2026-09-18). WebRTC's voice-processing unit owns the mic for
        // the whole call. On iOS 26.7 our SECOND capture input on the same device
        // comes up attached but DEAD -- buffers clock at the full ~47/sec carrying
        // constant zeros (measured peak -120 dBFS). Re-adding the input here, after
        // WebRTC has finished configuring the session, is the cheap shot at making
        // the handover work; the log line below records which port we actually bound
        // to so a failure tells us whether it is routing or arbitration.
        {
            AVAudioSession *sess = [AVAudioSession sharedInstance];
            AVAudioSessionPortDescription *inPort = sess.currentRoute.inputs.firstObject;
            NSLog(@"[HeyJoeCapturer] PRE-TAKE AUDIO: port=%@ type=%@ cat=%@ mode=%@ rate=%.0f inputAvailable=%d",
                  inPort.portName ?: @"(none)", inPort.portType ?: @"(none)",
                  sess.category, sess.mode, sess.sampleRate, sess.isInputAvailable);
        }

        NSLog(@"[HeyJoeCapturer] startRecordingToURL: isCapturing=%d, recordingState=%ld, "
              "existingWriter=%@(status=%ld), target=%s, URL=%@",
              self.isCapturing, (long)self.recordingState,
              self.assetWriter ? @"YES" : @"NO",
              (long)(self.assetWriter ? self.assetWriter.status : -1),
              self.recordingTargetResolution == HeyJoeRecordingResolution4K ? "4K" : "1080p",
              outputURL.path);

        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(nil);
            });
        }
    });
}

- (void)stopRecordingWithCompletionHandler:(void (^)(NSURL *, NSError *))completionHandler {
    dispatch_async(self.recordingQueue, ^{
        [self _stopRecordingInternalWithCompletionHandler:completionHandler];
    });
}

/// Must be called on recordingQueue.
- (void)_stopRecordingInternalWithCompletionHandler:(void (^)(NSURL *, NSError *))completionHandler {
    // Check for deferred errors
    if (self.recordingState == HJRecordingStateIdle && self.recordingSetupError) {
        NSError *setupErr = self.recordingSetupError;
        self.recordingSetupError = nil;
        NSLog(@"[HeyJoeCapturer] Reporting deferred recording setup error: %@", setupErr);
        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(nil, setupErr);
            });
        }
        return;
    }

    if (self.recordingState == HJRecordingStateIdle) {
        NSLog(@"[HeyJoeCapturer] Not recording, nothing to stop");
        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(nil, [NSError errorWithDomain:@"HeyJoeCapturer" code:7 userInfo:@{NSLocalizedDescriptionKey: @"Not recording"}]);
            });
        }
        return;
    }

    // Handle case where we're still in Starting state (no frames processed yet)
    if (self.recordingState == HJRecordingStateStarting) {
        NSLog(@"[HeyJoeCapturer] Recording stopped before any frames were processed");
        [self _cleanupRecordingState];
        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(nil, nil);
            });
        }
        return;
    }

    // Double-stop guard: if stop is already in progress, chain the completion handler
    if (self.recordingState == HJRecordingStateDraining ||
        self.recordingState == HJRecordingStateFinalizing) {
        NSLog(@"[HeyJoeCapturer] Stop already in progress (state=%ld), chaining completion",
              (long)self.recordingState);
        if (completionHandler) {
            void (^existing)(NSURL *, NSError *) = self.recordingCompletionHandler;
            self.recordingCompletionHandler = ^(NSURL *url, NSError *err) {
                if (existing) existing(url, err);
                dispatch_async(dispatch_get_main_queue(), ^{ completionHandler(url, err); });
            };
        }
        return;
    }

    NSURL *outputURL = self.recordingURL;

    NSLog(@"[HeyJoeCapturer] Stopping recording — state: %ld, assetWriter=%@",
          (long)self.recordingState,
          self.assetWriter ? @"exists" : @"nil");

    // Step 1: Stop accepting new frames
    // Do NOT nil pixelBufferAdaptor here — its pixel buffer pool must stay alive
    // until finishWritingWithCompletionHandler: completes. _cleanupRecordingState handles it.
    self.recordingActive = NO;
    self.recordingState = HJRecordingStateDraining;
    NSLog(@"[HeyJoeCapturer] recordingActive=NO, state=Draining — no more frames will be dispatched");

    // Step 2: Finalize asset writer
    self.recordingState = HJRecordingStateFinalizing;

    if (!self.assetWriter || self.assetWriter.status != AVAssetWriterStatusWriting) {
        // No writer or not in writing state
        NSError *writerError = self.assetWriter.error;
        AVAssetWriterStatus writerStatus = self.assetWriter ? self.assetWriter.status : -1;

        if (!self.assetWriter || writerStatus == AVAssetWriterStatusUnknown) {
            NSLog(@"[HeyJoeCapturer] No frames were written — recording too short");
            [self _cleanupRecordingState];
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(nil, nil);
                });
            }
        } else if (writerStatus == AVAssetWriterStatusCompleted) {
            NSLog(@"[HeyJoeCapturer] Asset writer already completed");
            [self _cleanupRecordingState];
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(outputURL, nil);
                });
            }
        } else {
            NSLog(@"[HeyJoeCapturer] Asset writer in unexpected state: %ld, error=%@",
                  (long)writerStatus, writerError);
            [self _cleanupRecordingState];
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (writerError) {
                        completionHandler(nil, writerError);
                    } else {
                        NSString *desc = [NSString stringWithFormat:
                            @"Recording failed — writer in state %ld (0=Unknown,3=Failed,4=Cancelled)",
                            (long)writerStatus];
                        completionHandler(nil, [NSError errorWithDomain:@"HeyJoeCapturer" code:8 userInfo:@{NSLocalizedDescriptionKey: desc}]);
                    }
                });
            }
        }
        return;
    }

    // Writer is in Writing state — finalize properly
    NSLog(@"[HeyJoeCapturer] Finishing asset writer...");
    [self.videoWriterInput markAsFinished];
    if (self.audioWriterInputAdded) {
        [self.audioWriterInput markAsFinished];
    }

    [self.assetWriter finishWritingWithCompletionHandler:^{
        // This completion runs on an arbitrary queue — dispatch back to recordingQueue
        dispatch_async(self.recordingQueue, ^{
            AVAssetWriterStatus finalStatus = self.assetWriter.status;
            NSError *finalError = self.assetWriter.error;

            if (finalStatus == AVAssetWriterStatusFailed) {
                NSLog(@"[HeyJoeCapturer] finishWriting completed but writer FAILED: %@", finalError);
                [self _cleanupRecordingState];
                if (completionHandler) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completionHandler(nil, finalError ?: [NSError errorWithDomain:@"HeyJoeCapturer" code:11
                            userInfo:@{NSLocalizedDescriptionKey: @"Recording finalization failed"}]);
                    });
                }
                return;
            }

            NSLog(@"[HeyJoeCapturer] Recording finished: %@", outputURL.path);

            // Log file size
            NSError *fsError = nil;
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outputURL.path error:&fsError];
            if (attrs) {
                unsigned long long fileSize = [attrs fileSize];
                NSLog(@"[HeyJoeCapturer] File size: %.2f MB", fileSize / (1024.0 * 1024.0));
            }

            [self _cleanupRecordingState];

            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(outputURL, nil);
                });
            }
        });
    }];
}

/// Must be called on recordingQueue. Resets all recording state to idle.
- (void)_cleanupRecordingState {
    self.recordingActive = NO;
    self.recordingStarting = NO;
    self.recordingState = HJRecordingStateIdle;
    self.hasWrittenFirstVideoFrame = NO;
    self.audioWriterInputAdded = NO;
    self.recordingStartTime = kCMTimeInvalid;
    self.recordingSetupError = nil;
    self.encodedFrameCount = 0;
    self.audioFrameCount = 0;
        self.audioPeakAbs = 0.0f;
    self.pixelBufferAdaptor = nil;
    if (self.scaleBufferPool) {
        CVPixelBufferPoolRelease(self.scaleBufferPool);
        self.scaleBufferPool = NULL;
    }
    self.assetWriter = nil;
    self.videoWriterInput = nil;
    self.audioWriterInput = nil;
    self.recordingURL = nil;
    self.recordingCompletionHandler = nil;
}

#pragma mark - AVCaptureVideoDataOutputSampleBufferDelegate

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {

    // Fast atomic check — early return if not capturing
    if (!self.isCapturing) return;

    // Handle video frames (delivered on videoOutputQueue)
    if (output == self.videoDataOutput) {
        CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (!pixelBuffer) return;

        CMTime timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        int64_t timeStampNs = CMTimeGetSeconds(timestamp) * NSEC_PER_SEC;

        // === WebRTC frame delivery (sync, fast, no I/O) ===
        RTCVideoRotation rotation = [self rtcVideoRotationForCurrentDeviceOrientation];

        int pbWidth = (int)CVPixelBufferGetWidth(pixelBuffer);
        int pbHeight = (int)CVPixelBufferGetHeight(pixelBuffer);

        // Center-crop to 16:9/9:16 BEFORE adapting. Scaling the full frame to the
        // adapted size is non-uniform when the sensor format is 4:3 — that stretched
        // the live feed on every device whose best capture format isn't 16:9.
        CGRect senderCrop = HJCenteredSixteenNineCrop(pbWidth, pbHeight);
        int cropW = (int)senderCrop.size.width;
        int cropH = (int)senderCrop.size.height;

        // Target 720p for WebRTC
        int adaptedWidth, adaptedHeight;
        if (cropW > cropH) {
            adaptedWidth = MIN(cropW, 1280);
            adaptedHeight = MIN(cropH, 720);
        } else {
            adaptedWidth = MIN(cropW, 720);
            adaptedHeight = MIN(cropH, 1280);
        }

        RTCCVPixelBuffer *rtcPixelBuffer = [[RTCCVPixelBuffer alloc]
            initWithPixelBuffer:pixelBuffer
                   adaptedWidth:adaptedWidth
                  adaptedHeight:adaptedHeight
                      cropWidth:cropW
                     cropHeight:cropH
                          cropX:(int)senderCrop.origin.x
                          cropY:(int)senderCrop.origin.y];
        RTCVideoFrame *videoFrame = [[RTCVideoFrame alloc] initWithBuffer:rtcPixelBuffer
                                                                 rotation:rotation
                                                              timeStampNs:timeStampNs];
        [self.delegate capturer:self didCaptureVideoFrame:videoFrame];

        // === Recording: dispatch to recordingQueue if active ===
        // Both recordingActive and recordingStarting are atomic — safe to read from videoOutputQueue
        if (self.recordingActive || self.recordingStarting) {
            // Retain pixel buffer for async dispatch to recordingQueue
            CVPixelBufferRetain(pixelBuffer);
            CMTime ts = timestamp; // value copy
            dispatch_async(self.recordingQueue, ^{
                [self _encodeVideoFrame:pixelBuffer timestamp:ts];
                CVPixelBufferRelease(pixelBuffer);
            });
        }
    }
    // Handle audio frames (delivered on audioOutputQueue)
    else if (output == self.audioDataOutput) {
        if (self.recordingActive) {
            CFRetain(sampleBuffer);
            dispatch_async(self.recordingQueue, ^{
                [self _handleAudioSample:sampleBuffer];
            });
        }
    }
}

/// Must be called on recordingQueue. Returns a scaled pixel buffer from the pool, or NULL on failure.
/// Caller must CVPixelBufferRelease the returned buffer.
- (CVPixelBufferRef)_scaledPixelBufferFromBuffer:(CVPixelBufferRef)sourceBuffer
                                           width:(int)targetWidth
                                          height:(int)targetHeight {
    // Create pool on first use (or if dimensions changed)
    if (!self.scaleBufferPool) {
        NSDictionary *poolAttrs = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (NSString *)kCVPixelBufferWidthKey: @(targetWidth),
            (NSString *)kCVPixelBufferHeightKey: @(targetHeight),
            (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
        };
        CVReturn status = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL,
                                                   (__bridge CFDictionaryRef)poolAttrs,
                                                   &_scaleBufferPool);
        if (status != kCVReturnSuccess) {
            NSLog(@"[HeyJoeCapturer] Failed to create scale buffer pool: %d", (int)status);
            return NULL;
        }
        NSLog(@"[HeyJoeCapturer] Created scale buffer pool: %dx%d", targetWidth, targetHeight);
    }

    CVPixelBufferRef destBuffer = NULL;
    CVReturn status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                          self.scaleBufferPool,
                                                          &destBuffer);
    if (status != kCVReturnSuccess || !destBuffer) {
        NSLog(@"[HeyJoeCapturer] Failed to get buffer from scale pool: %d", (int)status);
        return NULL;
    }

    CVPixelBufferLockBaseAddress(sourceBuffer, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(destBuffer, 0);

    // Center-crop the source to 16:9 before scaling. The writer target is always
    // 16:9, so scaling the full frame would stretch 4:3 sensor output. The crop
    // is expressed as plane offsets — no extra buffer copy.
    int srcW = (int)CVPixelBufferGetWidth(sourceBuffer);
    int srcH = (int)CVPixelBufferGetHeight(sourceBuffer);
    CGRect crop = HJCenteredSixteenNineCrop(srcW, srcH);
    int cropX = (int)crop.origin.x;
    int cropY = (int)crop.origin.y;
    int cropW = (int)crop.size.width;
    int cropH = (int)crop.size.height;

    // Scale Y plane (plane 0)
    size_t yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(sourceBuffer, 0);
    vImage_Buffer srcY = {
        .data = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(sourceBuffer, 0) + (size_t)cropY * yRowBytes + cropX,
        .height = (vImagePixelCount)cropH,
        .width = (vImagePixelCount)cropW,
        .rowBytes = yRowBytes
    };
    vImage_Buffer dstY = {
        .data = CVPixelBufferGetBaseAddressOfPlane(destBuffer, 0),
        .height = CVPixelBufferGetHeightOfPlane(destBuffer, 0),
        .width = CVPixelBufferGetWidthOfPlane(destBuffer, 0),
        .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(destBuffer, 0)
    };
    vImage_Error yErr = vImageScale_Planar8(&srcY, &dstY, NULL, kvImageNoFlags);

    // Scale CbCr plane (plane 1) — interleaved 2-byte pairs at half resolution.
    // cropX/cropY are even, so the byte offset is (cropY/2) rows + cropX bytes
    // (cropX/2 pairs × 2 bytes/pair).
    size_t cRowBytes = CVPixelBufferGetBytesPerRowOfPlane(sourceBuffer, 1);
    vImage_Buffer srcCbCr = {
        .data = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(sourceBuffer, 1) + (size_t)(cropY / 2) * cRowBytes + cropX,
        .height = (vImagePixelCount)(cropH / 2),
        .width = (vImagePixelCount)(cropW / 2),
        .rowBytes = cRowBytes
    };
    vImage_Buffer dstCbCr = {
        .data = CVPixelBufferGetBaseAddressOfPlane(destBuffer, 1),
        .height = CVPixelBufferGetHeightOfPlane(destBuffer, 1),
        .width = CVPixelBufferGetWidthOfPlane(destBuffer, 1),
        .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(destBuffer, 1)
    };
    vImage_Error cErr = vImageScale_CbCr8(&srcCbCr, &dstCbCr, NULL, kvImageNoFlags);

    CVPixelBufferUnlockBaseAddress(destBuffer, 0);
    CVPixelBufferUnlockBaseAddress(sourceBuffer, kCVPixelBufferLock_ReadOnly);

    if (yErr != kvImageNoError || cErr != kvImageNoError) {
        NSLog(@"[HeyJoeCapturer] vImage scale failed Y=%ld CbCr=%ld — dropping buffer", yErr, cErr);
        CVPixelBufferRelease(destBuffer);
        return NULL;
    }

    return destBuffer; // caller must CVPixelBufferRelease
}

/// Must be called on recordingQueue. Appends a pixel buffer via AVAssetWriterInputPixelBufferAdaptor.
- (void)_encodeVideoFrame:(CVPixelBufferRef)pixelBuffer timestamp:(CMTime)timestamp {
    // Check recording state
    if (self.recordingState != HJRecordingStateStarting &&
        self.recordingState != HJRecordingStateRecording) {
        return;
    }

    // Deferred asset writer setup on first frame
    if (self.recordingState == HJRecordingStateStarting && !self.assetWriter) {
        int actualWidth = (int)CVPixelBufferGetWidth(pixelBuffer);
        int actualHeight = (int)CVPixelBufferGetHeight(pixelBuffer);
        OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);
        NSLog(@"[HeyJoeCapturer] First encode frame: pixelBuffer=%dx%d format=%.4s",
              actualWidth, actualHeight, (char *)&pixelFormat);

        // Compute target dimensions and bitrate. The writer is ALWAYS 16:9 (9:16
        // portrait): sizing it from the raw sensor dimensions produced 4:3 files on
        // devices whose best capture format is 4:3, which stretch on 16:9 playback
        // surfaces. The scale stage center-crops every frame to match.
        CGRect writerCrop = HJCenteredSixteenNineCrop(actualWidth, actualHeight);
        int croppedWidth = (int)writerCrop.size.width;
        int croppedHeight = (int)writerCrop.size.height;

        int targetWidth, targetHeight;
        int bitrate;

        if (self.recordingTargetResolution == HeyJoeRecordingResolution1080p) {
            if (croppedWidth > croppedHeight) {
                targetWidth = MIN(croppedWidth, 1920);
                targetHeight = MIN(croppedHeight, 1080);
            } else {
                targetWidth = MIN(croppedWidth, 1080);
                targetHeight = MIN(croppedHeight, 1920);
            }
            bitrate = 10000000; // 10 Mbps for 1080p (H.264)
        } else {
            if (croppedWidth > croppedHeight) {
                targetWidth = MIN(croppedWidth, 3840);
                targetHeight = MIN(croppedHeight, 2160);
            } else {
                targetWidth = MIN(croppedWidth, 2160);
                targetHeight = MIN(croppedHeight, 3840);
            }
            bitrate = 18000000; // 18 Mbps for 4K (H.264) — was 25; ~28% smaller files for upload/storage (2026-07-23)
        }

        NSLog(@"[HeyJoeCapturer] Setting up asset writer: %dx%d @ %d Mbps H.264 (source: %dx%d, target: %s)",
              targetWidth, targetHeight, bitrate / 1000000,
              actualWidth, actualHeight,
              self.recordingTargetResolution == HeyJoeRecordingResolution4K ? "4K" : "1080p");

        self.writerTargetWidth = targetWidth;
        self.writerTargetHeight = targetHeight;

        if (![self _setupAssetWriterWithWidth:targetWidth height:targetHeight bitrate:bitrate]) {
            NSLog(@"[HeyJoeCapturer] Failed to setup asset writer");
            if (!self.lastRecordingFailurePoint) self.lastRecordingFailurePoint = @"assetWriterSetup";
            [self _failRecordingWithError:[NSError errorWithDomain:@"HeyJoeCapturer" code:5
                userInfo:@{NSLocalizedDescriptionKey: @"Asset writer setup failed"}]];
            return;
        }

        // Start writing
        if ([self.assetWriter startWriting]) {
            [self.assetWriter startSessionAtSourceTime:timestamp];
            self.recordingStartTime = timestamp;
            NSLog(@"[HeyJoeCapturer] Asset writer started at time: %.3f", CMTimeGetSeconds(timestamp));
        } else {
            NSError *writerErr = self.assetWriter.error;
            NSLog(@"[HeyJoeCapturer] RECORDING FAILURE at startWriting: domain=%@ code=%ld desc=%@ underlying=%@, writerStatus=%ld, URL=%@",
                  writerErr.domain, (long)writerErr.code, writerErr.localizedDescription,
                  writerErr.userInfo[NSUnderlyingErrorKey], (long)self.assetWriter.status, self.recordingURL);
            self.lastRecordingFailurePoint = @"startWriting";
            [self _failRecordingWithError:writerErr ?: [NSError errorWithDomain:@"HeyJoeCapturer" code:10
                userInfo:@{NSLocalizedDescriptionKey: @"Asset writer startWriting failed"}]];
            return;
        }

        // Transition: Starting → Recording
        self.recordingState = HJRecordingStateRecording;
        self.recordingActive = YES;
        self.recordingStarting = NO;
        NSLog(@"[HeyJoeCapturer] Recording state: Starting → Recording (recordingActive=YES)");
    }

    // Append pixel buffer via adaptor — scale down if needed for 1080p target
    if (self.assetWriter.status == AVAssetWriterStatusWriting) {
        self.encodedFrameCount++;
        if (self.encodedFrameCount <= 3) {
            size_t w = CVPixelBufferGetWidth(pixelBuffer);
            size_t h = CVPixelBufferGetHeight(pixelBuffer);
            OSType fmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
            Boolean isSurface = CVPixelBufferGetIOSurface(pixelBuffer) != NULL;
            NSLog(@"[HeyJoeCapturer] Frame #%d — PixelBuffer: %zux%zu format=%.4s ioSurface=%d writerStatus=%ld PTS=%.3f",
                  self.encodedFrameCount, w, h, (char *)&fmt, isSurface,
                  (long)self.assetWriter.status, CMTimeGetSeconds(timestamp));
        } else if (self.encodedFrameCount % 30 == 0) {
            NSLog(@"[HeyJoeCapturer] Encoding video frame #%d", self.encodedFrameCount);
        }

        // Scale if source dimensions exceed writer output dimensions
        CVPixelBufferRef bufferToAppend = pixelBuffer;
        CVPixelBufferRef scaledBuffer = NULL;
        int srcWidth = (int)CVPixelBufferGetWidth(pixelBuffer);
        int srcHeight = (int)CVPixelBufferGetHeight(pixelBuffer);

        if (srcWidth != self.writerTargetWidth || srcHeight != self.writerTargetHeight) {
            scaledBuffer = [self _scaledPixelBufferFromBuffer:pixelBuffer
                                                        width:self.writerTargetWidth
                                                       height:self.writerTargetHeight];
            if (scaledBuffer) {
                bufferToAppend = scaledBuffer;
            } else {
                // Drop frame rather than appending wrong-sized buffer which
                // would put the writer into AVAssetWriterStatusFailed.
                return;
            }
        }

        if (self.videoWriterInput.readyForMoreMediaData) {
            if ([self.pixelBufferAdaptor appendPixelBuffer:bufferToAppend withPresentationTime:timestamp]) {
                if (!self.hasWrittenFirstVideoFrame) {
                    self.hasWrittenFirstVideoFrame = YES;
                    NSLog(@"[HeyJoeCapturer] First video frame appended OK — writerStatus=%ld PTS=%.3f",
                          (long)self.assetWriter.status, CMTimeGetSeconds(timestamp));
                    self.fpsWindowFrames = 0;
                    self.fpsWindowStart = CACurrentMediaTime();
                    self.lowFpsNotified = NO;
                    self.firstVideoFrameWallClock = CACurrentMediaTime();
                    self.audioGuardChecked = NO;
                    self.audioAbsenceReported = NO;
                }

                // NO AUDIO AT ALL. The first-frame guard above only runs when a
                // sample actually arrives, so a dead mic would sail straight past
                // it and produce a silent take. Give the mic a few seconds to
                // deliver, then stop rather than record silence.
                if (!self.audioAbsenceReported && self.firstVideoFrameWallClock > 0 &&
                    (CACurrentMediaTime() - self.firstVideoFrameWallClock) > 4.0) {

                    // THE REAL FAILURE MODE. On 2026-09-17 a phone call killed the
                    // capture session's audio input; a few buffers still trickled
                    // through, so the takes were not silent-with-no-track — they had
                    // a nearly EMPTY track (which is why a tool reported "2.5 kHz":
                    // samples/duration, not band-limiting). A zero-check alone misses
                    // this. At 48 kHz the input delivers roughly 45 buffers/sec, so
                    // anything under ~5/sec over the first 4 seconds is a dying input,
                    // with a wide margin so normal jitter never trips it.
                    double secs = CACurrentMediaTime() - self.firstVideoFrameWallClock;
                    double perSec = secs > 0 ? (self.audioFrameCount / secs) : 0;

                    if (self.audioFrameCount == 0 || perSec < 5.0) {
                        self.audioAbsenceReported = YES;
                        if (scaledBuffer) CVPixelBufferRelease(scaledBuffer);
                        NSString *why = self.audioFrameCount == 0
                            ? @"no sound is reaching the recorder"
                            : [NSString stringWithFormat:@"sound is barely reaching the recorder (%.1f/sec, expected ~45)", perSec];
                        [self _failRecordingForAudio:why];
                        return;
                    }
                    // Healthy — do not check again for this take.
                    self.audioAbsenceReported = YES;
                }

                // Rolling delivered-fps check over ~2s of wall clock. Floor at 27
                // (30 minus jitter headroom); a throttled ~20fps take trips it. Fire
                // at most once per take.
                self.fpsWindowFrames++;
                CFTimeInterval elapsed = CACurrentMediaTime() - self.fpsWindowStart;
                if (elapsed >= 2.0) {
                    double fps = self.fpsWindowFrames / elapsed;
                    if (fps < 27.0 && !self.lowFpsNotified) {
                        self.lowFpsNotified = YES;
                        NSLog(@"[HeyJoeCapturer] Low delivered fps: %.1f (thermal/encode throttle)", fps);
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"HeyJoeLowFpsDetected"
                                                                            object:nil
                                                                          userInfo:@{ @"fps": @(fps) }];
                    }
                    self.fpsWindowFrames = 0;
                    self.fpsWindowStart = CACurrentMediaTime();
                }
            } else {
                NSError *appendErr = self.assetWriter.error;
                NSLog(@"[HeyJoeCapturer] RECORDING FAILURE at videoAppend: domain=%@ code=%ld desc=%@ underlying=%@, writerStatus=%ld",
                      appendErr.domain, (long)appendErr.code, appendErr.localizedDescription,
                      appendErr.userInfo[NSUnderlyingErrorKey], (long)self.assetWriter.status);
                self.lastRecordingFailurePoint = @"videoAppend";
                if (self.assetWriter.status == AVAssetWriterStatusFailed) {
                    if (scaledBuffer) CVPixelBufferRelease(scaledBuffer);
                    [self _failRecordingWithError:appendErr];
                    return;
                }
            }
        }

        if (scaledBuffer) CVPixelBufferRelease(scaledBuffer);
    } else if (self.assetWriter.status == AVAssetWriterStatusFailed) {
        NSError *err = self.assetWriter.error;
        NSLog(@"[HeyJoeCapturer] RECORDING FAILURE at writerFailed: domain=%@ code=%ld desc=%@ underlying=%@",
              err.domain, (long)err.code, err.localizedDescription, err.userInfo[NSUnderlyingErrorKey]);
        self.lastRecordingFailurePoint = @"writerFailed";
        [self _failRecordingWithError:err];
        return;
    }
}

#pragma mark - Helper Methods

+ (BOOL)formatSupportsPreferredStabilization:(AVCaptureDeviceFormat *)format {
    if (!format) return NO;
    // Only Standard is ever requested — the cinematic modes add 1-2s of latency.
    return [format isVideoStabilizationModeSupported:AVCaptureVideoStabilizationModeStandard];
}

+ (AVCaptureDeviceFormat *)bestFormatForDevice:(AVCaptureDevice *)device
                               targetFrameRate:(NSInteger)fps {
    if (!device) return nil;

    AVCaptureDeviceFormat *bestFormat = nil;
    int32_t bestPixelCount = 0;
    BOOL bestIs169 = NO;

    const int32_t maxPixelCount = 3840 * 2160;

    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        int32_t pixelCount = dims.width * dims.height;

        if (pixelCount > maxPixelCount) {
            continue;
        }

        BOOL supportsTargetFps = NO;
        for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
            if (range.maxFrameRate >= fps) {
                supportsTargetFps = YES;
                break;
            }
        }

        if (!supportsTargetFps) continue;

        FourCharCode pixelFormat = CMFormatDescriptionGetMediaSubType(format.formatDescription);
        BOOL isBiplanar = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                          pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);

        BOOL thisIs169 = HJIsSixteenNine(dims.width, dims.height);

        // A NATIVE 16:9 FORMAT BEATS ANY 4:3 FORMAT AT ANY RESOLUTION. Selecting purely on
        // pixel count landed on a 4:3 sensor format, and HJCenteredSixteenNineCrop then threw
        // away 25% of the picture to reach 16:9 — the "the meeting punches in on the subject"
        // reports. Capturing 16:9 natively makes that crop a no-op (its own math leaves an
        // already-16:9 frame untouched), so nothing at the three crop call sites changes.
        // Modern iPhones expose 3840x2160, so this does not cost resolution.
        if (bestFormat && thisIs169 != bestIs169) {
            if (thisIs169) {
                bestFormat = format;
                bestPixelCount = pixelCount;
                bestIs169 = YES;
            }
            continue;
        }

        if (pixelCount > bestPixelCount) {
            bestFormat = format;
            bestPixelCount = pixelCount;
            bestIs169 = thisIs169;
        } else if (pixelCount == bestPixelCount && bestFormat) {
            // Same resolution: break ties by (1) stabilization support, then (2) biplanar
            // pixel format. Stabilization wins because the highest-res format isn't always
            // the one that supports smoothing, and shake removal matters more than the
            // marginal pixel-format preference.
            BOOL bestStab = [self formatSupportsPreferredStabilization:bestFormat];
            BOOL thisStab = [self formatSupportsPreferredStabilization:format];
            FourCharCode bestPixelFormat = CMFormatDescriptionGetMediaSubType(bestFormat.formatDescription);
            BOOL bestBiplanar = (bestPixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                                 bestPixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
            if (thisStab != bestStab) {
                if (thisStab) bestFormat = format;
            } else if (isBiplanar && !bestBiplanar) {
                bestFormat = format;
            }
        }
    }

    if (bestFormat) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(bestFormat.formatDescription);
        NSLog(@"[HeyJoeCapturer] Best format for device (capped at 4K): %dx%d", dims.width, dims.height);
    }

    return bestFormat;
}

#pragma mark - Zoom Control

- (void)setZoomFactor:(CGFloat)zoomFactor
    completionHandler:(nullable void (^)(CGFloat actualZoom, CGFloat minZoom, CGFloat maxZoom, NSError * _Nullable error))completionHandler {

    if (isnan(zoomFactor) || isinf(zoomFactor) || zoomFactor < 0) {
        NSLog(@"[HeyJoeCapturer] setZoomFactor: Invalid zoom value: %f", zoomFactor);
        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(1.0, 1.0, 1.0, [NSError errorWithDomain:@"HeyJoeCapturer"
                                                                     code:10
                                                                 userInfo:@{NSLocalizedDescriptionKey: @"Invalid zoom factor"}]);
            });
        }
        return;
    }

    dispatch_async(self.captureQueue, ^{
        AVCaptureDevice *device = self.videoInput.device;
        if (!device) {
            NSLog(@"[HeyJoeCapturer] setZoomFactor: No device available");
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(1.0, 1.0, 1.0, [NSError errorWithDomain:@"HeyJoeCapturer"
                                                                         code:11
                                                                     userInfo:@{NSLocalizedDescriptionKey: @"No device available"}]);
                });
            }
            return;
        }

        NSError *error = nil;
        if ([device lockForConfiguration:&error]) {
            CGFloat minZoom = device.minAvailableVideoZoomFactor;
            CGFloat maxZoom = device.maxAvailableVideoZoomFactor;
            CGFloat clampedZoom = MAX(minZoom, MIN(zoomFactor, maxZoom));

            [device rampToVideoZoomFactor:clampedZoom withRate:4.0];

            [device unlockForConfiguration];
            NSLog(@"[HeyJoeCapturer] Zoom set to %.2f (range: %.2f-%.2f)", clampedZoom, minZoom, maxZoom);

            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(clampedZoom, minZoom, maxZoom, nil);
                });
            }
        } else {
            NSLog(@"[HeyJoeCapturer] Failed to lock device for zoom: %@", error);
            if (completionHandler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionHandler(1.0, 1.0, 1.0, error);
                });
            }
        }
    });
}

- (void)getZoomInfoWithCompletionHandler:(void (^)(CGFloat currentZoom, CGFloat minZoom, CGFloat maxZoom))completionHandler {
    dispatch_async(self.captureQueue, ^{
        AVCaptureDevice *device = self.videoInput.device;
        CGFloat currentZoom = 1.0;
        CGFloat minZoom = 1.0;
        CGFloat maxZoom = 1.0;

        if (device) {
            currentZoom = device.videoZoomFactor;
            minZoom = device.minAvailableVideoZoomFactor;
            maxZoom = device.maxAvailableVideoZoomFactor;
        }

        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(currentZoom, minZoom, maxZoom);
            });
        }
    });
}

- (void)setZoomFactorImmediate:(CGFloat)zoomFactor {
    if (isnan(zoomFactor) || isinf(zoomFactor) || zoomFactor <= 0) {
        return;
    }

    dispatch_async(self.captureQueue, ^{
        AVCaptureDevice *device = self.videoInput.device;
        if (!device) {
            return;
        }

        NSError *error = nil;
        if ([device lockForConfiguration:&error]) {
            CGFloat minZoom = device.minAvailableVideoZoomFactor;
            CGFloat maxZoom = device.maxAvailableVideoZoomFactor;
            CGFloat clamped = MAX(minZoom, MIN(zoomFactor, maxZoom));

            // Direct set (no ramp) so a drag/slider tracks the finger responsively.
            device.videoZoomFactor = clamped;
            [device unlockForConfiguration];
        } else {
            NSLog(@"[HeyJoeCapturer] setZoomFactorImmediate: lock failed: %@", error);
        }
    });
}

- (void)getZoomConfigWithCompletionHandler:(void (^)(NSDictionary *config))completionHandler {
    dispatch_async(self.captureQueue, ^{
        AVCaptureDevice *device = self.videoInput.device;
        CGFloat currentZoom = 1.0;
        CGFloat minZoom = 1.0;
        CGFloat maxZoom = 1.0;
        CGFloat wideBase = 1.0;
        BOOL isMultiLens = NO;
        NSString *devicePosition = @"unknown";
        NSMutableArray<NSNumber *> *switchOver = [NSMutableArray array];

        if (device) {
            // Position lets JS tell WHOSE config this is — a camera flip completes
            // asynchronously, so reads right after a flip still describe the old
            // camera and callers retry until the position matches what they expect.
            if (device.position == AVCaptureDevicePositionFront) {
                devicePosition = @"front";
            } else if (device.position == AVCaptureDevicePositionBack) {
                devicePosition = @"back";
            }

            currentZoom = device.videoZoomFactor;
            minZoom = device.minAvailableVideoZoomFactor;
            maxZoom = device.maxAvailableVideoZoomFactor;

            if (@available(iOS 13.0, *)) {
                NSArray<AVCaptureDevice *> *constituents = device.constituentDevices;
                NSArray<NSNumber *> *factors = device.virtualDeviceSwitchOverVideoZoomFactors;
                isMultiLens = constituents.count > 1;

                if (factors) {
                    [switchOver addObjectsFromArray:factors];
                }

                if (isMultiLens) {
                    // UI "1x" is the wide lens. Its raw videoZoomFactor base is the
                    // switch-over factor just below it (because anything below that is
                    // the ultra-wide). If wide is the first constituent (no ultra-wide,
                    // e.g. dual W+T), the base is simply 1.0.
                    NSInteger wideIndex = -1;
                    for (NSInteger i = 0; i < (NSInteger)constituents.count; i++) {
                        if ([constituents[i].deviceType isEqualToString:AVCaptureDeviceTypeBuiltInWideAngleCamera]) {
                            wideIndex = i;
                            break;
                        }
                    }
                    if (wideIndex > 0 && (NSInteger)factors.count >= wideIndex) {
                        wideBase = [factors[wideIndex - 1] doubleValue];
                    } else {
                        wideBase = 1.0;
                    }
                }
            }
        }

        NSDictionary *config = @{
            @"currentZoom": @(currentZoom),
            @"minZoom": @(minZoom),
            @"maxZoom": @(maxZoom),
            @"wideBaseZoomFactor": @(wideBase),
            @"isMultiLens": @(isMultiLens),
            @"devicePosition": devicePosition,
            @"switchOverZoomFactors": switchOver
        };

        if (completionHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completionHandler(config);
            });
        }
    });
}

@end
