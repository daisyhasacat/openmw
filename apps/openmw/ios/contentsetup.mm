#include "contentsetup.hpp"
#include "launcherbridge.h"

#include <SDL_stdinc.h>

// SDL2 disables its UIKit pump when SDL_main returns; setup returns early to keep UIKit responsive.
extern "C" void SDL_iPhoneSetEventPump(SDL_bool enabled);

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#include <compression.h>

#include <algorithm>
#include <cstdlib>
#include <vector>

namespace
{
    NSString* hashFile(NSURL* url)
    {
        NSInputStream* stream = [NSInputStream inputStreamWithURL:url];
        [stream open];
        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);
        uint8_t bytes[65536];
        NSInteger count;
        while ((count = [stream read:bytes maxLength:sizeof(bytes)]) > 0)
            CC_SHA256_Update(&context, bytes, static_cast<CC_LONG>(count));
        [stream close];
        if (count < 0)
            return nil;
        uint8_t result[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(result, &context);
        NSMutableString* hex = [NSMutableString string];
        for (uint8_t value : result)
            [hex appendFormat:@"%02x", value];
        return hex;
    }

    bool isDigest(id value)
    {
        if (![value isKindOfClass:NSString.class] || [value length] != 64)
            return false;
        return [value rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location == NSNotFound;
    }

    bool safePath(id value)
    {
        if (![value isKindOfClass:NSString.class] || ![value hasPrefix:@"Data/"] || [value containsString:@"\\"])
            return false;
        for (NSString* part in [value componentsSeparatedByString:@"/"])
            if (!part.length || [part isEqual:@"."] || [part isEqual:@".."] || [part hasPrefix:@"."])
                return false;
        return true;
    }

    NSString* const bundleFormat = @"deflate-members-v1";

    // iOS moves the app's data container when the app is reinstalled or updated, so the installed
    // config refers to downloads relative to the user config directory (Documents/config/openmw).
    NSString* const contentToken = @"?userconfig?../../Content/";

    NSURL* installedConfigURL()
    {
        NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        return [documents URLByAppendingPathComponent:@"config/openmw/openmw.cfg"];
    }

    // Earlier builds wrote absolute container paths; rewrite them to the relocatable form.
    void repairInstalledConfig()
    {
        NSURL* url = installedConfigURL();
        NSString* config = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
        if (!config) return;
        NSRegularExpression* absolute = [NSRegularExpression
            regularExpressionWithPattern:@"^data=\"/[^\"\\n]*/Documents/Content/" options:NSRegularExpressionAnchorsMatchLines error:nil];
        NSString* repaired = [absolute stringByReplacingMatchesInString:config options:0 range:NSMakeRange(0, config.length)
            withTemplate:[@"data=\"" stringByAppendingString:[NSRegularExpression escapedTemplateForString:contentToken]]];
        if (![repaired isEqual:config])
            [repaired writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

// Streams a profile bundle (files concatenated in manifest order, each a raw-deflate stream or
// stored as-is) and writes every file as it arrives, verifying size and SHA-256 per file.
// All extraction runs on the session's serial delegate queue; callbacks arrive on the main queue.
@interface OMWBundleReader : NSObject <NSURLSessionDataDelegate>
@property(nonatomic, copy) void (^progress)(int64_t received, NSUInteger index);
@property(nonatomic, copy) void (^finished)(NSString* error);
/// Reads the members start..<end; a range request unless that is the whole bundle.
- (instancetype)initWithURL:(NSURL*)url entries:(NSArray*)entries start:(NSUInteger)start end:(NSUInteger)end root:(NSURL*)root;
- (void)start;
- (void)cancel;
@end

@implementation OMWBundleReader
{
    NSURL* _url;
    NSArray* _entries;
    NSURL* _root;
    NSUInteger _start;
    NSUInteger _end;
    NSURLSession* _session;
    NSURLSessionDataTask* _task;
    NSMutableSet<NSString*>* _directories;
    std::vector<uint8_t> _buffer;
    NSUInteger _index;
    BOOL _open;
    BOOL _deflate;
    BOOL _ended;
    BOOL _reported;
    int64_t _remaining;
    int64_t _written;
    int64_t _received;
    CFAbsoluteTime _lastProgress;
    FILE* _file;
    NSURL* _staging;
    NSURL* _destination;
    CC_SHA256_CTX _sha;
    compression_stream _stream;
    NSString* _error;
}

- (instancetype)initWithURL:(NSURL*)url entries:(NSArray*)entries start:(NSUInteger)start end:(NSUInteger)end root:(NSURL*)root
{
    if ((self = [super init]))
    {
        _url = url;
        _entries = entries;
        _start = start;
        _end = end;
        _index = start;
        _root = root;
        _directories = [NSMutableSet set];
        _buffer.resize(1 << 20);
    }
    return self;
}

- (void)start
{
    NSURLSessionConfiguration* configuration = NSURLSessionConfiguration.defaultSessionConfiguration;
    configuration.timeoutIntervalForRequest = 60;
    configuration.timeoutIntervalForResource = 7 * 24 * 3600;
    NSOperationQueue* queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    queue.qualityOfService = NSQualityOfServiceUserInitiated;
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:queue];
    NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:_url];
    if ([self isPartial])
    {
        NSDictionary* last = _entries[_end - 1];
        const long long end = [last[@"offset"] longLongValue] + [last[@"stored"] longLongValue] - 1;
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", [_entries[_start][@"offset"] longLongValue], end]
            forHTTPHeaderField:@"Range"];
    }
    _task = [_session dataTaskWithRequest:request];
    [_task resume];
}

- (void)cancel
{
    [_task cancel];
}

- (BOOL)isPartial
{
    return _start > 0 || _end < _entries.count;
}

- (void)URLSession:(NSURLSession*)session dataTask:(NSURLSessionDataTask*)task didReceiveResponse:(NSURLResponse*)response
    completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
    (void)session; (void)task;
    const long long offset = [_entries[_start][@"offset"] longLongValue];
    NSHTTPURLResponse* http = (NSHTTPURLResponse*)response;
    BOOL valid = http.statusCode == ([self isPartial] ? 206 : 200);
    if (valid && [self isPartial])
        valid = [[http valueForHTTPHeaderField:@"Content-Range"] hasPrefix:[NSString stringWithFormat:@"bytes %lld-", offset]];
    if (!valid)
        _error = @"The server could not send the profile bundle. Retry after checking the server.";
    completionHandler(valid ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession*)session dataTask:(NSURLSessionDataTask*)task didReceiveData:(NSData*)data
{
    (void)session;
    if (_error) return;
    [data enumerateByteRangesUsingBlock:^(const void* bytes, NSRange range, BOOL* stop) {
        if (![self consume:static_cast<const uint8_t*>(bytes) length:range.length])
            *stop = YES;
    }];
    if (_error) { [task cancel]; return; }
    _received += data.length;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - _lastProgress > 0.1)
    {
        _lastProgress = now;
        const int64_t received = _received;
        const NSUInteger index = _index;
        void (^progress)(int64_t, NSUInteger) = self.progress;
        dispatch_async(dispatch_get_main_queue(), ^{ if (progress) progress(received, index); });
    }
}

- (BOOL)failWith:(NSString*)message
{
    if (!_error) _error = message;
    return NO;
}

- (BOOL)consume:(const uint8_t*)bytes length:(size_t)length
{
    while (true)
    {
        if (!_open)
        {
            if (_index == _end)
                return length == 0 || [self failWith:@"The profile bundle contains unexpected data."];
            if (![self openEntry]) return NO;
        }
        if (_remaining == 0)
        {
            if (![self closeEntry]) return NO;
            continue;
        }
        if (length == 0) return YES;
        const size_t take = static_cast<size_t>(std::min<int64_t>(_remaining, static_cast<int64_t>(length)));
        if (![self process:bytes length:take]) return NO;
        bytes += take;
        length -= take;
        _remaining -= take;
    }
}

- (BOOL)write:(const uint8_t*)bytes length:(size_t)length
{
    if (length == 0) return YES;
    if (_written + static_cast<int64_t>(length) > [_entries[_index][@"size"] longLongValue])
        return [self failWith:@"A file in the profile bundle is larger than its manifest entry."];
    if (fwrite(bytes, 1, length, _file) != length)
        return [self failWith:@"Cannot save the download. Check available storage."];
    CC_SHA256_Update(&_sha, bytes, static_cast<CC_LONG>(length));
    _written += length;
    return YES;
}

- (BOOL)process:(const uint8_t*)bytes length:(size_t)length
{
    if (!_deflate)
        return [self write:bytes length:length];
    if (_ended)
        return [self failWith:@"A compressed file in the profile bundle is corrupt."];
    _stream.src_ptr = bytes;
    _stream.src_size = length;
    return [self inflate:0];
}

- (BOOL)inflate:(int)flags
{
    while (true)
    {
        _stream.dst_ptr = _buffer.data();
        _stream.dst_size = _buffer.size();
        const size_t pending = _stream.src_size;
        const compression_status status = compression_stream_process(&_stream, flags);
        if (status == COMPRESSION_STATUS_ERROR)
            return [self failWith:@"A compressed file in the profile bundle is corrupt."];
        const size_t produced = _buffer.size() - _stream.dst_size;
        if (![self write:_buffer.data() length:produced])
            return NO;
        if (status == COMPRESSION_STATUS_END)
        {
            _ended = YES;
            return _stream.src_size == 0 || [self failWith:@"A compressed file in the profile bundle is corrupt."];
        }
        // Without FINALIZE, wait for more input once this chunk is consumed. With FINALIZE the
        // decoder may return OK with spare output space while it still holds data, so continue
        // until END and treat only a call that makes no progress as truncation.
        if (!flags && _stream.src_size == 0 && _stream.dst_size != 0)
            return YES;
        if (produced == 0 && _stream.src_size == pending)
            return [self failWith:@"A compressed file in the profile bundle is truncated."];
    }
}

- (BOOL)openEntry
{
    NSDictionary* entry = _entries[_index];
    _destination = [_root URLByAppendingPathComponent:entry[@"path"]];
    NSURL* directory = [_destination URLByDeletingLastPathComponent];
    if (![_directories containsObject:directory.path])
    {
        NSError* error = nil;
        if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:&error])
            return [self failWith:error.localizedDescription];
        [_directories addObject:directory.path];
    }
    _staging = [_destination URLByAppendingPathExtension:@"download-bundle"];
    _file = fopen(_staging.fileSystemRepresentation, "wb");
    if (!_file)
        return [self failWith:@"Cannot save the download. Check available storage."];
    CC_SHA256_Init(&_sha);
    _written = 0;
    _remaining = [entry[@"stored"] longLongValue];
    _deflate = [entry[@"encoding"] isEqual:@"deflate"];
    _ended = NO;
    if (_deflate && compression_stream_init(&_stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) != COMPRESSION_STATUS_OK)
    {
        fclose(_file);
        _file = nullptr;
        return [self failWith:@"Cannot start decompression."];
    }
    _open = YES;
    return YES;
}

- (void)discardEntry
{
    if (!_open) return;
    if (_deflate) compression_stream_destroy(&_stream);
    if (_file) fclose(_file);
    _file = nullptr;
    _open = NO;
    [NSFileManager.defaultManager removeItemAtURL:_staging error:nil];
}

- (BOOL)closeEntry
{
    if (_deflate && !_ended)
    {
        _stream.src_ptr = nullptr;
        _stream.src_size = 0;
        if (![self inflate:COMPRESSION_STREAM_FINALIZE]) return NO;
    }
    NSDictionary* entry = _entries[_index];
    const BOOL closed = fclose(_file) == 0;
    _file = nullptr;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &_sha);
    NSMutableString* hex = [NSMutableString stringWithCapacity:64];
    for (uint8_t value : digest)
        [hex appendFormat:@"%02x", value];
    if (!closed)
        return [self failWith:@"Cannot save the download. Check available storage."];
    if (_written != [entry[@"size"] longLongValue] || ![hex isEqual:entry[@"sha256"]])
        return [self failWith:@"File verification failed. The server content may have changed; restart the server and retry."];
    if (_deflate) compression_stream_destroy(&_stream);
    _open = NO;
    [NSFileManager.defaultManager removeItemAtURL:_destination error:nil];
    NSError* error = nil;
    if (![NSFileManager.defaultManager moveItemAtURL:_staging toURL:_destination error:&error])
        return [self failWith:error.localizedDescription];
    ++_index;
    return YES;
}

- (void)URLSession:(NSURLSession*)session task:(NSURLSessionTask*)task didCompleteWithError:(NSError*)error
{
    (void)task;
    if (!_error && !error)
        [self consume:nullptr length:0];
    NSString* message = _error;
    if (!message && error)
        message = error.localizedDescription;
    if (!message && (_open || _index != _end))
        message = @"The download ended early. Retry to continue from the last verified file.";
    [self discardEntry];
    [session finishTasksAndInvalidate];
    if (_reported) return;
    _reported = YES;
    void (^finished)(NSString*) = self.finished;
    const int64_t received = _received;
    const NSUInteger index = _index;
    void (^progress)(int64_t, NSUInteger) = self.progress;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (progress) progress(received, index);
        if (finished) finished(message);
    });
}

@end

@interface OMWContentSetup : UIViewController <NSNetServiceBrowserDelegate, NSNetServiceDelegate, NSURLSessionDownloadDelegate>
@property(nonatomic, strong) NSNetServiceBrowser* browser;
@property(nonatomic, strong) NSMutableArray<NSNetService*>* services;
@property(nonatomic, strong) UIButton* serverButton;
@property(nonatomic, strong) UISegmentedControl* profile;
@property(nonatomic, strong) UILabel* status;
@property(nonatomic, strong) UIProgressView* progress;
@property(nonatomic, strong) UIButton* downloadButton;
@property(nonatomic, strong) UIButton* removeButton;
@property(nonatomic, strong) UIButton* cancelButton;
@property(nonatomic) NSUInteger generation;
@property(nonatomic, strong) NSURLSession* session;
@property(nonatomic, strong) NSURL* baseURL;
@property(nonatomic, strong) NSArray* profiles;
@property(nonatomic, strong) NSDictionary* manifest;
@property(nonatomic, strong) NSArray* entries;
@property(nonatomic, strong) NSURL* releaseURL;
@property(nonatomic, strong) NSURL* configURL;
@property(nonatomic, strong) NSURL* profileURL;
@property(nonatomic) NSUInteger index;
@property(nonatomic) int64_t completedBytes;
@property(nonatomic) int64_t totalBytes;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL keepingScreenAwake;
@property(nonatomic, strong) OMWBundleReader* reader;
/// The manifest as downloaded, kept with the installed revision so a later sync knows its files without hashing.
@property(nonatomic, strong) NSData* manifestData;
@property(nonatomic, copy) NSString* profileID;
/// Runs of manifest entries still to download, as NSRange values, and the bundle bytes they and the finished ones take.
@property(nonatomic, strong) NSArray<NSValue*>* runs;
@property(nonatomic) NSUInteger runIndex;
@property(nonatomic) int64_t downloadTotal;
@property(nonatomic) int64_t downloadDone;
/// Called after a download installs or removes the active profile's openmw.cfg.
@property(nonatomic) void (*changed)(void);
@end

@implementation OMWContentSetup
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel* title = [UILabel new];
    title.text = @"OpenMW Content";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleLargeTitle];
    UILabel* description = [UILabel new];
    description.text = @"Choose a server on your local network, then download a Vanilla or Modded profile. Verified files are kept for future downloads.";
    description.numberOfLines = 0;
    self.serverButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.serverButton setTitle:@"Searching for servers…" forState:UIControlStateNormal];
    [self.serverButton addTarget:self action:@selector(chooseServer) forControlEvents:UIControlEventTouchUpInside];
    self.profile = [[UISegmentedControl alloc] initWithItems:@[@"Vanilla", @"Modded"]];
    self.profile.selectedSegmentIndex = 0;
    [self.profile addTarget:self action:@selector(profileChanged) forControlEvents:UIControlEventValueChanged];
    self.status = [UILabel new];
    self.status.numberOfLines = 0;
    self.status.text = @"Start the OpenMW content service on your computer. Allow local network access when prompted.";
    self.progress = [UIProgressView new];
    self.downloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.downloadButton setTitle:@"Download profile" forState:UIControlStateNormal];
    self.downloadButton.enabled = NO;
    [self.downloadButton addTarget:self action:@selector(download) forControlEvents:UIControlEventTouchUpInside];
    NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    self.configURL = [documents URLByAppendingPathComponent:@"config/openmw/openmw.cfg"];
    self.removeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.removeButton setTitle:@"Remove installed download" forState:UIControlStateNormal];
    [self.removeButton addTarget:self action:@selector(removeInstalled) forControlEvents:UIControlEventTouchUpInside];
    self.removeButton.enabled = [self installedRelease] != nil;
    self.cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelButton setTitle:@"Cancel download" forState:UIControlStateNormal];
    self.cancelButton.enabled = NO;
    [self.cancelButton addTarget:self action:@selector(cancelDownload) forControlEvents:UIControlEventTouchUpInside];
    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, description, self.serverButton,
        self.profile, self.status, self.progress, self.downloadButton, self.removeButton, self.cancelButton]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 20;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView* scroll = [UIScrollView new];
    UIView* canvas = [UIView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    canvas.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:canvas];
    [canvas addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [canvas.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [canvas.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [canvas.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [canvas.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [canvas.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        [canvas.heightAnchor constraintGreaterThanOrEqualToAnchor:scroll.frameLayoutGuide.heightAnchor],
        [stack.centerXAnchor constraintEqualToAnchor:canvas.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:canvas.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:600],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:canvas.leadingAnchor constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:canvas.trailingAnchor constant:-24],
        [stack.topAnchor constraintGreaterThanOrEqualToAnchor:canvas.topAnchor constant:24],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:canvas.bottomAnchor constant:-24]
    ]];
    NSLayoutConstraint* preferredWidth = [stack.widthAnchor constraintEqualToAnchor:canvas.widthAnchor multiplier:0.85];
    preferredWidth.priority = UILayoutPriorityDefaultHigh;
    preferredWidth.active = YES;
    NSURLSessionConfiguration* configuration = NSURLSessionConfiguration.defaultSessionConfiguration;
    configuration.timeoutIntervalForRequest = 60;
    configuration.timeoutIntervalForResource = 7 * 24 * 3600;
    self.session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:NSOperationQueue.mainQueue];
    self.services = [NSMutableArray array];
    self.browser = [NSNetServiceBrowser new];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_openmw-content._tcp." inDomain:@"local."];
}
- (void)netServiceBrowser:(NSNetServiceBrowser*)browser didFindService:(NSNetService*)service moreComing:(BOOL)more
{
    (void)browser; (void)more;
    [self.services addObject:service];
    if (!self.busy && !self.baseURL)
        self.status.text = [NSString stringWithFormat:@"Found %@. Resolving its address…", service.name];
    service.delegate = self;
    [service resolveWithTimeout:10];
}
- (void)netServiceBrowser:(NSNetServiceBrowser*)browser didRemoveService:(NSNetService*)service moreComing:(BOOL)more
{
    (void)browser; (void)more;
    [self.services removeObject:service];
}
- (void)netService:(NSNetService*)service didNotResolve:(NSDictionary*)error
{
    if (!self.busy && !self.baseURL)
        self.status.text = [NSString stringWithFormat:@"Could not resolve %@ (%@). Check the local network connection.", service.name, error];
}
- (void)netServiceDidResolveAddress:(NSNetService*)service
{
    if (!self.baseURL && !self.busy)
        [self connect:service];
}
- (void)netServiceBrowser:(NSNetServiceBrowser*)browser didNotSearch:(NSDictionary*)error
{
    (void)browser;
    if (self.baseURL || self.busy) return;
    self.status.text = [NSString stringWithFormat:@"Discovery failed (%@). Check Local Network permission in Settings.", error];
}
- (void)chooseServer
{
    if (self.busy)
        return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Local content servers" message:nil preferredStyle:UIAlertControllerStyleAlert];
    for (NSNetService* service in self.services)
        if (service.hostName.length && service.port > 0)
            [alert addAction:[UIAlertAction actionWithTitle:service.name style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self connect:service]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)connect:(NSNetService*)service
{
    NSURLComponents* components = [NSURLComponents new];
    components.scheme = @"http";
    components.host = service.hostName;
    components.port = @(service.port);
    components.path = @"/";
    self.baseURL = components.URL;
    [self.serverButton setTitle:service.name forState:UIControlStateNormal];
    self.downloadButton.enabled = NO;
    self.status.text = @"Reading available profiles…";
    NSURL* selected = self.baseURL;
    [[self.session dataTaskWithURL:[selected URLByAppendingPathComponent:@"profiles.json"] completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        NSDictionary* result = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![selected isEqual:self.baseURL]) return;
            if (error || [(NSHTTPURLResponse*)response statusCode] != 200 || ![result isKindOfClass:NSDictionary.class]
                || ![result[@"profiles"] isKindOfClass:NSArray.class])
            { [self fail:@"Could not read this server. Check that it is running."]; return; }
            self.profiles = result[@"profiles"];
            [self profileChanged];
        });
    }] resume];
}
- (NSDictionary*)selectedProfile
{
    NSString* wanted = self.profile.selectedSegmentIndex == 0 ? @"vanilla" : @"modded";
    for (id item in self.profiles)
        if ([item isKindOfClass:NSDictionary.class] && [item[@"id"] isEqual:wanted])
            return item;
    return nil;
}
- (void)profileChanged
{
    NSDictionary* selected = [self selectedProfile];
    self.downloadButton.enabled = selected != nil && !self.busy;
    if (selected && !self.busy)
    {
        NSString* size = [NSByteCountFormatter stringFromByteCount:[selected[@"size"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile];
        if ([selected[@"download"] isKindOfClass:NSNumber.class])
            size = [NSString stringWithFormat:@"%@ (%@ compressed download)", size,
                [NSByteCountFormatter stringFromByteCount:[selected[@"download"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile]];
        NSURL* installed = [self installedRelease];
        NSString* installedProfile = installed ? [NSString stringWithContentsOfURL:[installed URLByAppendingPathComponent:@".omw-profile"]
            encoding:NSUTF8StringEncoding error:nil] : nil;
        NSString* state = @"Files already on this device are reused.";
        NSString* action = @"Download profile";
        if (isDigest(selected[@"revision"]) && [installed.lastPathComponent isEqual:selected[@"revision"]])
        {
            state = @"Installed and up to date.";
            action = @"Verify profile";
        }
        else if ([installedProfile isEqual:selected[@"id"]])
        {
            state = @"An update is available; only changed files are downloaded.";
            action = @"Update profile";
        }
        [self.downloadButton setTitle:action forState:UIControlStateNormal];
        self.status.text = [NSString stringWithFormat:@"%@ — %@ files, %@. %@", selected[@"name"], selected[@"files"], size, state];
    }
}
// SwiftUI can recreate this controller while a transfer is still running.
- (void)keepScreenAwake:(BOOL)keepAwake
{
    static NSUInteger activeTransfers = 0;
    static BOOL previousIdleTimerDisabled = NO;
    if (self.keepingScreenAwake == keepAwake) return;

    self.keepingScreenAwake = keepAwake;
    UIApplication* application = UIApplication.sharedApplication;
    if (keepAwake)
    {
        if (activeTransfers++ == 0)
        {
            previousIdleTimerDisabled = application.idleTimerDisabled;
            application.idleTimerDisabled = YES;
        }
    }
    else if (--activeTransfers == 0)
        application.idleTimerDisabled = previousIdleTimerDisabled;
}
- (void)setWorking:(BOOL)working
{
    if (!working)
        [self keepScreenAwake:NO];
    self.busy = working;
    self.cancelButton.enabled = working;
    self.profile.enabled = !working;
    self.serverButton.enabled = !working;
    self.downloadButton.enabled = !working && [self selectedProfile] != nil;
    self.removeButton.enabled = !working && [self installedRelease] != nil;
}
- (void)fail:(NSString*)message
{
    [self setWorking:NO];
    self.status.text = message;
}
- (void)download
{
    if (self.busy || ![self selectedProfile]) return;
    [self setWorking:YES];
    const NSUInteger generation = ++self.generation;
    self.progress.progress = 0;
    [self keepScreenAwake:YES];
    self.status.text = @"Reading download manifest…";
    self.profileID = [self selectedProfile][@"id"];
    self.profileURL = [self.baseURL URLByAppendingPathComponent:[@"profiles/" stringByAppendingString:self.profileID]];
    [[self.session dataTaskWithURL:[self.profileURL URLByAppendingPathComponent:@"manifest.json"] completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        id result = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.busy) return;
            if (error || [(NSHTTPURLResponse*)response statusCode] != 200 || ![result isKindOfClass:NSDictionary.class]
                || ![result[@"version"] isEqual:@1] || !isDigest(result[@"revision"]) || ![result[@"files"] isKindOfClass:NSArray.class]
                || ![result[@"config"] isKindOfClass:NSDictionary.class] || !isDigest(result[@"config"][@"sha256"])
                || ![result[@"config"][@"size"] isKindOfClass:NSNumber.class])
            { [self fail:@"The server returned an invalid manifest."]; return; }
            NSMutableSet* names = [NSMutableSet set];
            int64_t total = 0;
            for (id entry in result[@"files"])
            {
                if (![entry isKindOfClass:NSDictionary.class] || !safePath(entry[@"path"]) || !isDigest(entry[@"sha256"])
                    || ![entry[@"size"] isKindOfClass:NSNumber.class] || [entry[@"size"] longLongValue] < 0
                    || [names containsObject:[entry[@"path"] lowercaseString]] || [entry[@"size"] longLongValue] > INT64_MAX - total)
                { [self fail:@"The server manifest contains invalid or duplicate file paths."]; return; }
                [names addObject:[entry[@"path"] lowercaseString]];
                total += [entry[@"size"] longLongValue];
            }
            self.manifest = result;
            self.manifestData = data;
            self.entries = result[@"files"];
            self.totalBytes = total;
            self.completedBytes = 0;
            self.index = 0;
            NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
            self.releaseURL = [documents URLByAppendingPathComponent:[@"Content/" stringByAppendingString:result[@"revision"]]];
            if (self.entries.count && [self validBundle:result])
                [self planBundle];
            else
                [self nextFile];
        });
    }] resume];
}
- (BOOL)validBundle:(NSDictionary*)manifest
{
    NSDictionary* bundle = manifest[@"bundle"];
    if (![bundle isKindOfClass:NSDictionary.class] || ![bundle[@"format"] isEqual:bundleFormat]
        || ![bundle[@"size"] isKindOfClass:NSNumber.class])
        return NO;
    int64_t end = 0;
    for (NSDictionary* entry in manifest[@"files"])
    {
        id offset = entry[@"offset"], stored = entry[@"stored"], encoding = entry[@"encoding"];
        if (![offset isKindOfClass:NSNumber.class] || ![stored isKindOfClass:NSNumber.class]
            || [offset longLongValue] != end || [stored longLongValue] < 0 || [stored longLongValue] > INT64_MAX - end)
            return NO;
        if ([encoding isEqual:@"store"] ? [stored longLongValue] != [entry[@"size"] longLongValue] : ![encoding isEqual:@"deflate"])
            return NO;
        end += [stored longLongValue];
    }
    return end == [bundle[@"size"] longLongValue];
}
- (void)planBundle
{
    // Sync: keep what this revision already has, clone unchanged files from the installed revision, and download the
    // rest as runs of the bundle. Files reach their final paths only after verification, so a file of the right size
    // there is complete; the installed revision's saved manifest says what its files are without hashing them.
    const NSUInteger generation = self.generation;
    self.status.text = @"Checking the files already on this device…";
    NSArray* entries = self.entries;
    NSURL* release = self.releaseURL;
    NSURL* previous = [self installedRelease];
    if ([previous.lastPathComponent isEqual:release.lastPathComponent])
        previous = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager* files = NSFileManager.defaultManager;
        NSMutableDictionary<NSString*, NSString*>* previousHashes = nil;
        NSMutableDictionary<NSString*, NSString*>* previousPaths = nil;
        NSData* saved = previous ? [NSData dataWithContentsOfURL:[previous URLByAppendingPathComponent:@".omw-manifest.json"]] : nil;
        NSDictionary* savedManifest = saved ? [NSJSONSerialization JSONObjectWithData:saved options:0 error:nil] : nil;
        if ([savedManifest isKindOfClass:NSDictionary.class] && [savedManifest[@"files"] isKindOfClass:NSArray.class])
        {
            previousHashes = [NSMutableDictionary dictionary];
            previousPaths = [NSMutableDictionary dictionary];
            for (NSDictionary* entry in savedManifest[@"files"])
                if ([entry isKindOfClass:NSDictionary.class] && safePath(entry[@"path"]) && isDigest(entry[@"sha256"]))
                {
                    previousHashes[entry[@"path"]] = entry[@"sha256"];
                    previousPaths[entry[@"sha256"]] = entry[@"path"];
                }
        }
        NSMutableSet<NSString*>* directories = [NSMutableSet set];
        NSMutableArray<NSValue*>* runs = [NSMutableArray array];
        NSUInteger present = 0, reused = 0;
        int64_t missingBytes = 0, downloadBytes = 0;
        for (NSUInteger i = 0; i < entries.count; ++i)
        {
            NSDictionary* entry = entries[i];
            NSString* path = entry[@"path"];
            NSURL* destination = [release URLByAppendingPathComponent:path];
            NSNumber* size = entry[@"size"];
            if ([[files attributesOfItemAtPath:destination.path error:nil][NSFileSize] isEqual:size])
            { ++present; continue; }
            NSString* candidate = nil;
            if (previous && previousHashes)
                candidate = [previousHashes[path] isEqual:entry[@"sha256"]] ? path : previousPaths[entry[@"sha256"]];
            else if (previous)
                candidate = path;
            NSURL* source = candidate ? [previous URLByAppendingPathComponent:candidate] : nil;
            if (source && [[files attributesOfItemAtPath:source.path error:nil][NSFileSize] isEqual:size]
                && (previousHashes || [hashFile(source) isEqual:entry[@"sha256"]]))
            {
                NSURL* directory = [destination URLByDeletingLastPathComponent];
                if (![directories containsObject:directory.path])
                {
                    [files createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
                    [directories addObject:directory.path];
                }
                [files removeItemAtURL:destination error:nil];
                // An APFS clone: instant, and it shares storage with the installed revision.
                if ([files copyItemAtURL:source toURL:destination error:nil])
                { ++reused; continue; }
            }
            missingBytes += size.longLongValue;
            downloadBytes += [entry[@"stored"] longLongValue];
            NSRange last = runs.lastObject.rangeValue;
            if (runs.count && NSMaxRange(last) == i)
                runs[runs.count - 1] = [NSValue valueWithRange:NSMakeRange(last.location, last.length + 1)];
            else
                [runs addObject:[NSValue valueWithRange:NSMakeRange(i, 1)]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.busy) return;
            [files createDirectoryAtURL:release withIntermediateDirectories:YES attributes:nil error:nil];
            NSNumber* available = nil;
            [release getResourceValue:&available forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
            if (available && available.longLongValue < missingBytes)
            { [self fail:@"There is not enough free storage for this profile. Free some space and retry."]; return; }
            self.runs = runs;
            self.runIndex = 0;
            self.downloadTotal = downloadBytes;
            self.downloadDone = 0;
            self.completedBytes = 0;
            const NSUInteger missing = static_cast<NSUInteger>(entries.count) - present - reused;
            self.status.text = [NSString stringWithFormat:@"%lu files reused, %lu to download (%@).",
                static_cast<unsigned long>(present + reused), static_cast<unsigned long>(missing),
                [NSByteCountFormatter stringFromByteCount:downloadBytes countStyle:NSByteCountFormatterCountStyleFile]];
            [self downloadNextRun];
        });
    });
}
- (void)downloadNextRun
{
    if (self.runIndex == self.runs.count)
    { [self installConfig]; return; }
    const NSUInteger generation = self.generation;
    const NSRange run = self.runs[self.runIndex].rangeValue;
    int64_t runBytes = 0;
    for (NSUInteger i = run.location; i < NSMaxRange(run); ++i)
        runBytes += [self.entries[i][@"stored"] longLongValue];
    const int64_t total = self.downloadTotal;
    const int64_t done = self.downloadDone;
    const NSUInteger count = self.entries.count;
    OMWBundleReader* reader = [[OMWBundleReader alloc] initWithURL:[self.profileURL URLByAppendingPathComponent:@"bundle"]
        entries:self.entries start:run.location end:NSMaxRange(run) root:self.releaseURL];
    __weak OMWContentSetup* weakSelf = self;
    reader.progress = ^(int64_t received, NSUInteger index) {
        OMWContentSetup* setup = weakSelf;
        if (!setup || generation != setup.generation || !setup.busy) return;
        setup.progress.progress = total ? static_cast<float>(done + received) / total : 1;
        setup.status.text = [NSString stringWithFormat:@"Downloading %@ of %@ — file %lu / %lu",
            [NSByteCountFormatter stringFromByteCount:done + received countStyle:NSByteCountFormatterCountStyleFile],
            [NSByteCountFormatter stringFromByteCount:total countStyle:NSByteCountFormatterCountStyleFile],
            static_cast<unsigned long>(std::min(index + 1, count)), static_cast<unsigned long>(count)];
    };
    reader.finished = ^(NSString* error) {
        OMWContentSetup* setup = weakSelf;
        if (!setup || generation != setup.generation || !setup.busy) return;
        setup.reader = nil;
        if (error)
        { [setup fail:error]; return; }
        setup.downloadDone += runBytes;
        ++setup.runIndex;
        [setup downloadNextRun];
    };
    self.reader = reader;
    [reader start];
}
- (void)nextFile
{
    if (!self.busy) return;
    const NSUInteger generation = self.generation;
    if (self.index == self.entries.count)
    { [self installConfig]; return; }
    NSDictionary* entry = self.entries[self.index];
    self.status.text = [NSString stringWithFormat:@"%lu / %lu — %@", static_cast<unsigned long>(self.index + 1), static_cast<unsigned long>(self.entries.count), entry[@"path"]];
    NSURL* destination = [self.releaseURL URLByAppendingPathComponent:entry[@"path"]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary* attributes = [NSFileManager.defaultManager attributesOfItemAtPath:destination.path error:nil];
        BOOL verified = [attributes[NSFileSize] isEqual:entry[@"size"]] && [hashFile(destination) isEqual:entry[@"sha256"]];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.busy) return;
            if (verified) { [self finishedFile]; return; }
            [NSFileManager.defaultManager createDirectoryAtURL:self.releaseURL withIntermediateDirectories:YES attributes:nil error:nil];
            NSNumber* available = nil;
            [self.releaseURL getResourceValue:&available forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
            if (available && available.longLongValue < [entry[@"size"] longLongValue])
            { [self fail:@"There is not enough free storage for the next file. Free some space and retry."]; return; }
            NSURL* url = [[self.profileURL URLByAppendingPathComponent:@"files"] URLByAppendingPathComponent:entry[@"path"]];
            NSURLSessionDownloadTask* task = [self.session downloadTaskWithURL:url];
            task.taskDescription = [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(generation)];
            [task resume];
        });
    });
}
- (void)finishedFile
{
    self.completedBytes += [self.entries[self.index][@"size"] longLongValue];
    self.progress.progress = self.totalBytes ? static_cast<float>(self.completedBytes) / self.totalBytes : 1;
    ++self.index;
    [self nextFile];
}
- (void)URLSession:(NSURLSession*)session downloadTask:(NSURLSessionDownloadTask*)task didWriteData:(int64_t)written totalBytesWritten:(int64_t)total totalBytesExpectedToWrite:(int64_t)expected
{
    (void)session; (void)written; (void)expected;
    if (!self.busy || task.taskDescription.integerValue != static_cast<NSInteger>(self.generation)) return;
    self.progress.progress = self.totalBytes ? static_cast<float>(self.completedBytes + total) / self.totalBytes : 0;
}
- (void)URLSession:(NSURLSession*)session downloadTask:(NSURLSessionDownloadTask*)task didFinishDownloadingToURL:(NSURL*)location
{
    (void)session;
    const NSUInteger generation = self.generation;
    if (!self.busy || task.taskDescription.integerValue != static_cast<NSInteger>(generation)) return;
    if ([(NSHTTPURLResponse*)task.response statusCode] != 200)
    { [self fail:@"File download failed. Retry after checking the server."]; return; }
    NSDictionary* entry = self.entries[self.index];
    NSURL* destination = [self.releaseURL URLByAppendingPathComponent:entry[@"path"]];
    NSError* error = nil;
    [NSFileManager.defaultManager createDirectoryAtURL:[destination URLByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:&error];
    NSURL* staging = [destination URLByAppendingPathExtension:[NSString stringWithFormat:@"download-%lu", static_cast<unsigned long>(generation)]];
    [NSFileManager.defaultManager removeItemAtURL:staging error:nil];
    if (error || ![NSFileManager.defaultManager moveItemAtURL:location toURL:staging error:&error])
    { [self fail:error ? error.localizedDescription : @"Cannot save the download. Check available storage."]; return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary* attributes = [NSFileManager.defaultManager attributesOfItemAtPath:staging.path error:nil];
        BOOL verified = [attributes[NSFileSize] isEqual:entry[@"size"]] && [hashFile(staging) isEqual:entry[@"sha256"]];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.busy)
            { [NSFileManager.defaultManager removeItemAtURL:staging error:nil]; return; }
            if (!verified)
            { [NSFileManager.defaultManager removeItemAtURL:staging error:nil]; [self fail:@"File verification failed. The server content may have changed; restart the server and retry."]; return; }
            [NSFileManager.defaultManager removeItemAtURL:destination error:nil];
            NSError* saveError = nil;
            if (![NSFileManager.defaultManager moveItemAtURL:staging toURL:destination error:&saveError])
            { [self fail:saveError.localizedDescription]; return; }
            [self finishedFile];
        });
    });
}
- (void)URLSession:(NSURLSession*)session task:(NSURLSessionTask*)task didCompleteWithError:(NSError*)error
{
    (void)session;
    if (!self.busy || ![task isKindOfClass:NSURLSessionDownloadTask.class]
        || task.taskDescription.integerValue != static_cast<NSInteger>(self.generation)) return;
    if (error) [self fail:error.localizedDescription];
}
- (void)installConfig
{
    const NSUInteger generation = self.generation;
    self.status.text = @"Verifying and installing openmw.cfg…";
    [[self.session dataTaskWithURL:[self.profileURL URLByAppendingPathComponent:@"openmw.cfg"] completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        NSString* config = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        if (data) CC_SHA256(data.bytes, static_cast<CC_LONG>(data.length), digest);
        NSMutableString* sha = [NSMutableString string];
        if (data) for (uint8_t value : digest) [sha appendFormat:@"%02x", value];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.busy) return;
            if (error || [(NSHTTPURLResponse*)response statusCode] != 200 || !config
                || ![sha isEqual:self.manifest[@"config"][@"sha256"]]
                || data.length != [self.manifest[@"config"][@"size"] unsignedLongLongValue])
            { [self fail:@"Could not verify openmw.cfg. Your installed profile has not been changed."]; return; }
            // Saved with the revision, so that the next sync can reuse its files without hashing them.
            [self.manifestData writeToURL:[self.releaseURL URLByAppendingPathComponent:@".omw-manifest.json"] atomically:YES];
            [self.profileID writeToURL:[self.releaseURL URLByAppendingPathComponent:@".omw-profile"] atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            NSString* installedConfig = [config stringByReplacingOccurrencesOfString:@"{{CONTENT_ROOT}}"
                withString:[contentToken stringByAppendingString:self.releaseURL.lastPathComponent]];
            NSError* saveError = nil;
            [NSFileManager.defaultManager createDirectoryAtURL:[self.configURL URLByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:&saveError];
            if (saveError || ![installedConfig writeToURL:self.configURL atomically:YES encoding:NSUTF8StringEncoding error:&saveError])
            { [self fail:saveError.localizedDescription]; return; }
            [self setWorking:NO];
            self.progress.progress = 1;
            self.status.text = @"Profile installed. Use Launch OpenMW to play.";
            if (self.changed) self.changed();
        });
    }] resume];
}
- (NSURL*)installedRelease
{
    NSString* config = [NSString stringWithContentsOfURL:self.configURL encoding:NSUTF8StringEncoding error:nil];
    NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL* content = [documents URLByAppendingPathComponent:@"Content"];
    NSString* prefix = [@"data=\"" stringByAppendingString:contentToken];
    for (NSString* line in [config componentsSeparatedByString:@"\n"])
        if ([line hasPrefix:prefix])
        {
            NSString* revision = [[[line substringFromIndex:prefix.length] componentsSeparatedByString:@"/"] firstObject];
            if (isDigest(revision))
                return [content URLByAppendingPathComponent:revision];
        }
    return nil;
}
- (void)removeInstalled
{
    if (self.busy) return;
    NSURL* release = [self installedRelease];
    if (!release) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Remove installed download?"
        message:@"This removes the active downloaded game files and configuration. Saves and other downloads are kept. You can download the profile again from the server."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove download" style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        [self setWorking:YES];
        self.cancelButton.enabled = NO;
        self.status.text = @"Removing downloaded profile…";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSError* error = nil;
            BOOL removed = [NSFileManager.defaultManager removeItemAtURL:self.configURL error:&error];
            if (removed && [NSFileManager.defaultManager fileExistsAtPath:release.path])
                [NSFileManager.defaultManager removeItemAtURL:release error:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setWorking:NO];
                self.progress.progress = 0;
                self.status.text = error ? error.localizedDescription : @"Downloaded profile removed. Saves and other downloads are unchanged.";
                if (removed && self.changed) self.changed();
            });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
/// Stops discovery and transfers before the game starts; the session would otherwise keep this controller alive.
- (void)shutDown
{
    ++self.generation;
    [self keepScreenAwake:NO];
    [self.browser stop];
    [self.reader cancel];
    self.reader = nil;
    [self.session invalidateAndCancel];
}
- (void)cancelDownload
{
    if (!self.busy) return;
    const NSUInteger cancelled = self.generation++;
    [self.reader cancel];
    self.reader = nil;
    [self.session getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask*>* tasks) {
        for (NSURLSessionTask* task in tasks)
            if ([task isKindOfClass:NSURLSessionDownloadTask.class]
                && task.taskDescription.integerValue <= static_cast<NSInteger>(cancelled))
                [task cancel];
    }];
    [self setWorking:NO];
    self.status.text = @"Download cancelled. Verified files are kept for retry.";
}

@end

// iOS 27 terminates apps that have not adopted the UIScene lifecycle. Windows (the setup
// screen's and SDL's) attach themselves to the connected scene, so the delegate only holds it.
@interface OMWSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation OMWSceneDelegate
// Keep the iPadOS window controls out of the game's way (the game runs full screen).
- (UISceneWindowingControlStyle*)preferredWindowingControlStyleForScene:(UIWindowScene*)scene API_AVAILABLE(ios(26.0))
{
    (void)scene;
    return UISceneWindowingControlStyle.minimalStyle;
}

@end

namespace
{
    // The content setup screens the launcher shows; stopped before the game starts.
    NSHashTable<OMWContentSetup*>* contentSetups()
    {
        static NSHashTable<OMWContentSetup*>* setups = [NSHashTable weakObjectsHashTable];
        return setups;
    }

    // Set by showContentSetup; the launcher's play callback is a plain C function.
    std::function<void()> sStartGame;
    UIWindow* sLauncherWindow = nil;
    bool sStartingGame = false;

    void playGame()
    {
        if (sStartingGame)
            return;
        sStartingGame = true;
        for (OMWContentSetup* setup in contentSetups())
            [setup shutDown];
        [contentSetups() removeAllObjects];
        sLauncherWindow.hidden = YES;
        sLauncherWindow.rootViewController = nil;
        sLauncherWindow = nil;
        // SDL pumps UIKit from the synchronous game loop. Starting it in a main-queue block
        // would keep that queue occupied and prevent UIKit's queued input callbacks from running.
        CFRunLoopRef runLoop = CFRunLoopGetMain();
        CFRunLoopPerformBlock(runLoop, kCFRunLoopDefaultMode, ^{
            SDL_iPhoneSetEventPump(SDL_TRUE);
            if (sStartGame)
                sStartGame();
            SDL_iPhoneSetEventPump(SDL_FALSE);
        });
        CFRunLoopWakeUp(runLoop);
    }
}

extern "C" void* omw_ios_content_setup_create(void (*changed)(void))
{
    OMWContentSetup* controller = [OMWContentSetup new];
    controller.changed = changed;
    [contentSetups() addObject:controller];
    return (__bridge_retained void*)controller;
}

namespace Ios
{
    void showContentSetup(std::function<void()> startGame)
    {
        @autoreleasepool
        {
            repairInstalledConfig();
            sStartGame = std::move(startGame);

            // Development aid: `devicectl device process launch --environment-variables
            // '{"OPENMW_IOS_AUTOPLAY":"1"}'` starts the installed profile without the launcher.
            if (const char* autoplay = std::getenv("OPENMW_IOS_AUTOPLAY"); autoplay && *autoplay == '1'
                && [NSFileManager.defaultManager fileExistsAtPath:installedConfigURL().path])
            {
                playGame();
                return;
            }

            UIViewController* launcher = (__bridge_transfer UIViewController*)omw_ios_launcher_create(&playGame);
            UIWindowScene* scene = nil;
            for (UIScene* candidate in UIApplication.sharedApplication.connectedScenes)
                if ([candidate isKindOfClass:UIWindowScene.class])
                { scene = static_cast<UIWindowScene*>(candidate); break; }
            // SDL_main runs from application:didFinishLaunching:, which under the scene lifecycle
            // can precede the scene connection. A window without a scene is never displayed.
            UIWindow* window = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [UIWindow new];
            window.windowLevel = UIWindowLevelNormal;
            window.rootViewController = launcher;
            sLauncherWindow = window;
            if (scene)
            {
                [window makeKeyAndVisible];
                return;
            }
            __block id observer = [NSNotificationCenter.defaultCenter
                addObserverForName:UISceneWillConnectNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification* note) {
                            if (![note.object isKindOfClass:UIWindowScene.class])
                                return;
                            [NSNotificationCenter.defaultCenter removeObserver:observer];
                            observer = nil;
                            if (!sLauncherWindow)
                                return;
                            sLauncherWindow.windowScene = static_cast<UIWindowScene*>(note.object);
                            [sLauncherWindow makeKeyAndVisible];
                        }];
        }
    }
}
