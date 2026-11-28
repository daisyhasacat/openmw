#include "contentsetup.hpp"

#include <SDL_stdinc.h>

// SDL2 disables its UIKit pump when SDL_main returns; setup returns early to keep UIKit responsive.
extern "C" void SDL_iPhoneSetEventPump(SDL_bool enabled);

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>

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
}

@interface OMWContentSetup : UIViewController <NSNetServiceBrowserDelegate, NSNetServiceDelegate, NSURLSessionDownloadDelegate>
@property(nonatomic, strong) NSNetServiceBrowser* browser;
@property(nonatomic, strong) NSMutableArray<NSNetService*>* services;
@property(nonatomic, strong) UIButton* serverButton;
@property(nonatomic, strong) UISegmentedControl* profile;
@property(nonatomic, strong) UILabel* status;
@property(nonatomic, strong) UIProgressView* progress;
@property(nonatomic, strong) UIButton* downloadButton;
@property(nonatomic, strong) UIButton* playButton;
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
@property(nonatomic, copy) void (^completion)(BOOL);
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
    self.playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.playButton setTitle:@"Play installed profile" forState:UIControlStateNormal];
    [self.playButton addTarget:self action:@selector(startGame) forControlEvents:UIControlEventTouchUpInside];
    NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    self.configURL = [documents URLByAppendingPathComponent:@"config/openmw/openmw.cfg"];
    self.playButton.enabled = [NSFileManager.defaultManager fileExistsAtPath:self.configURL.path];
    self.removeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.removeButton setTitle:@"Remove installed download" forState:UIControlStateNormal];
    [self.removeButton addTarget:self action:@selector(removeInstalled) forControlEvents:UIControlEventTouchUpInside];
    self.removeButton.enabled = [self installedRelease] != nil;
    self.cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelButton setTitle:@"Cancel download" forState:UIControlStateNormal];
    self.cancelButton.enabled = NO;
    [self.cancelButton addTarget:self action:@selector(cancelDownload) forControlEvents:UIControlEventTouchUpInside];
    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, description, self.serverButton,
        self.profile, self.status, self.progress, self.downloadButton, self.playButton, self.removeButton, self.cancelButton]];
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
        self.status.text = [NSString stringWithFormat:@"%@ — %@ files, %@. Existing downloads are verified and reused.", selected[@"name"], selected[@"files"],
            [NSByteCountFormatter stringFromByteCount:[selected[@"size"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile]];
}
- (void)setWorking:(BOOL)working
{
    self.busy = working;
    self.cancelButton.enabled = working;
    self.profile.enabled = !working;
    self.serverButton.enabled = !working;
    self.downloadButton.enabled = !working && [self selectedProfile] != nil;
    self.playButton.enabled = !working && [NSFileManager.defaultManager fileExistsAtPath:self.configURL.path];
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
    self.status.text = @"Reading download manifest…";
    self.profileURL = [self.baseURL URLByAppendingPathComponent:[@"profiles/" stringByAppendingString:[self selectedProfile][@"id"]]];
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
            self.entries = result[@"files"];
            self.totalBytes = total;
            self.completedBytes = 0;
            self.index = 0;
            NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
            self.releaseURL = [documents URLByAppendingPathComponent:[@"Content/" stringByAppendingString:result[@"revision"]]];
            [self nextFile];
        });
    }] resume];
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
            NSString* installedConfig = [config stringByReplacingOccurrencesOfString:@"{{CONTENT_ROOT}}" withString:self.releaseURL.path];
            NSError* saveError = nil;
            [NSFileManager.defaultManager createDirectoryAtURL:[self.configURL URLByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:&saveError];
            if (saveError || ![installedConfig writeToURL:self.configURL atomically:YES encoding:NSUTF8StringEncoding error:&saveError])
            { [self fail:saveError.localizedDescription]; return; }
            [self setWorking:NO];
            self.progress.progress = 1;
            self.status.text = @"Profile installed. Ready to play.";
        });
    }] resume];
}
- (NSURL*)installedRelease
{
    NSString* config = [NSString stringWithContentsOfURL:self.configURL encoding:NSUTF8StringEncoding error:nil];
    NSURL* documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL* content = [documents URLByAppendingPathComponent:@"Content"];
    NSString* prefix = [@"data=\"" stringByAppendingString:[content.path stringByAppendingString:@"/"]];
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
            });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)startGame
{
    if (self.busy) return;
    void (^completion)(BOOL) = self.completion;
    self.completion = nil;
    if (completion) completion(YES);
}
- (void)cancelDownload
{
    if (!self.busy) return;
    const NSUInteger cancelled = self.generation++;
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
@end

namespace Ios
{
    void showContentSetup(std::function<void()> startGame)
    {
        @autoreleasepool
        {
            OMWContentSetup* controller = [OMWContentSetup new];
            UIWindowScene* scene = nil;
            for (UIScene* candidate in UIApplication.sharedApplication.connectedScenes)
                if ([candidate isKindOfClass:UIWindowScene.class])
                { scene = static_cast<UIWindowScene*>(candidate); break; }
            // SDL_main runs from application:didFinishLaunching:, which under the scene lifecycle
            // can precede the scene connection. A window without a scene is never displayed.
            UIWindow* window = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [UIWindow new];
            window.windowLevel = UIWindowLevelNormal;
            window.rootViewController = controller;
            __weak OMWContentSetup* weakController = controller;
            controller.completion = ^(BOOL play) {
                OMWContentSetup* setup = weakController;
                [setup.browser stop];
                [setup.session invalidateAndCancel];
                window.hidden = YES;
                window.rootViewController = nil;
                if (play)
                    dispatch_async(dispatch_get_main_queue(), ^{
                        SDL_iPhoneSetEventPump(SDL_TRUE);
                        startGame();
                        SDL_iPhoneSetEventPump(SDL_FALSE);
                    });
            };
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
                            window.windowScene = static_cast<UIWindowScene*>(note.object);
                            [window makeKeyAndVisible];
                        }];
        }
    }
}
