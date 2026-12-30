#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <dlfcn.h>
#import <objc/runtime.h>

// These selectors belong to the selected Xcode's DVTFoundation, DVTPortal, DVTAppStoreConnect and IDEFoundation.
@interface NSObject (XcodeAccounts)
+ (instancetype)accountWithUsername:(NSString *)username alternateDSID:(NSString *)dsid token:(NSString *)token;
- (NSObject *)servicesSessionWithError:(NSError **)error;
+ (instancetype)shared;
- (NSObject *)appStoreConnectExtensionAndReturnError:(NSError **)error;
- (NSObject *)actorForCredentialsProvider:(NSObject *)account;
- (NSObject *)result;
- (NSError *)error;
- (NSArray<NSString *> *)developerTeamIds;
- (NSArray<NSString *> *)userVisibleRolesForDeveloperTeamId:(NSString *)teamID;
- (NSString *)teamNameFor:(NSString *)teamID error:(NSError **)error;
+ (NSArray *)teamsForSession:(NSObject *)session error:(NSError **)error;
- (NSString *)teamID;
- (NSString *)name;
- (BOOL)isFreeProvisioningTeam;
- (NSObject *)memberInformation;
- (NSString *)roleDescription;
- (NSObject *)permissions;
- (BOOL)canCreateCertificatesOfType:(NSObject *)type requiredRole:(NSString **)role;
- (BOOL)canRevokeCertificatesOfType:(NSObject *)type;
+ (NSSet *)allCertificateTypes;
- (NSString *)identifier;
- (BOOL)isLegacyType;
- (instancetype)initWithType:(NSObject *)type isManaged:(BOOL)managed;
+ (instancetype)defaultPortal;
- (NSArray *)portalCertificatesWithSession:(NSObject *)session team:(NSObject *)team type:(NSObject *)type
              memberSpecificCertificates:(NSArray **)specific error:(NSError **)error;
- (NSObject *)createAndInstallCertificateWithSession:(NSObject *)session team:(NSObject *)team type:(NSObject *)type error:(NSError **)error;
- (BOOL)revokeWithSession:(NSObject *)session error:(NSError **)error;
- (NSObject *)serialNumber;
- (NSString *)serialNumberString;
- (instancetype)initWithSerialNumber:(NSObject *)serialNumber certificateType:(NSObject *)type;
- (void)updateWithPortalCertificate:(NSObject *)portal localCertificate:(NSObject *)local;
- (NSUInteger)state;
- (NSString *)creator;
- (NSDate *)dateCreated;
+ (instancetype)defaultCertificateManager;
- (NSSet *)signingCertificates;
- (NSObject *)signingCertificate;
- (NSString *)portalTeamID;
- (NSObject *)portalCertificateType;
- (BOOL)isManaged;
- (NSString *)commonName;
- (NSDate *)expirationDate;
+ (NSArray *)profilesWithSession:(NSObject *)session team:(NSObject *)team error:(NSError **)error;
- (NSString *)UUID;
- (BOOL)isActive;
- (BOOL)downloadWithSession:(NSObject *)session error:(NSError **)error;
- (NSData *)profileData;
- (NSObject *)profileType;
- (NSObject *)portalPlatform;
- (NSObject *)portalProgram;
- (NSObject *)profileProvider;
+ (NSString *)provisioningProfilePathExtension;
- (NSError *)errorForMissingProfileData;
+ (instancetype)defaultDownloader;
- (NSArray *)manualProfiles:(NSArray *)profiles;
+ (NSObject *)platformForIdentifier:(NSString *)identifier;
+ (BOOL)registerDevice:(NSObject *)device session:(NSObject *)session team:(NSObject *)team error:(NSError **)error;
@end

@interface RegisterPortalDevice : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) NSObject *platform;
@end

@implementation RegisterPortalDevice
@end

static void fail(NSString *message) __attribute__((noreturn));
static void fail(NSString *message) {
    fprintf(stderr, "%s\n", message.UTF8String);
    exit(1);
}

static NSString *errorMessage(NSString *operation, NSError *error) {
    if (!error) return [operation stringByAppendingString:@": Xcode did not return a result."];
    NSMutableOrderedSet *messages = [NSMutableOrderedSet orderedSet];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    while (error && ![seen containsObject:error]) {
        [seen addObject:error];
        [messages addObject:[NSString stringWithFormat:@"%@ %ld: %@", error.domain, (long)error.code, error.localizedDescription]];
        if (error.localizedFailureReason.length && ![error.localizedDescription containsString:error.localizedFailureReason]) {
            [messages addObject:error.localizedFailureReason];
        }
        if (error.localizedRecoverySuggestion.length) [messages addObject:error.localizedRecoverySuggestion];
        error = error.userInfo[NSUnderlyingErrorKey];
    }
    return [NSString stringWithFormat:@"%@: %@", operation, [messages.array componentsJoinedByString:@"\n"]];
}

static void failWithError(NSString *operation, NSError *error) __attribute__((noreturn));
static void failWithError(NSString *operation, NSError *error) {
    fail(errorMessage(operation, error));
}

static Class xcodeClass(NSString *name) {
    Class cls = NSClassFromString(name);
    if (!cls) fail([NSString stringWithFormat:@"Xcode did not load %@.", name]);
    return cls;
}

// Keep SwiptermDarwin's saved Xcode login in the guest. Only public signing metadata goes back to the app.
static NSString *accountValue(NSString *service, NSString *account) {
    NSDictionary *query = @{
        (id)kSecClass: (id)kSecClassGenericPassword,
        (id)kSecAttrService: service,
        (id)kSecAttrAccount: account,
        (id)kSecUseDataProtectionKeychain: @YES,
        (id)kSecAttrSynchronizable: @NO,
        (id)kSecAttrAccessGroup: @"59GAB85EFG.com.apple.dt.Xcode",
        (id)kSecReturnData: @YES,
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecItemNotFound) return nil;
    if (status != errSecSuccess) {
        failWithError([@"SecItemCopyMatching " stringByAppendingString:service],
                      [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil]);
    }
    return [[NSString alloc] initWithData:CFBridgingRelease(result) encoding:NSUTF8StringEncoding];
}

static NSObject *developerAccount(NSString *username) {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.dt.Xcode"];
    NSArray *accounts = [defaults dictionaryForKey:@"DVTDeveloperAccountManagerAppleIDLists"][@"IDE.Identifiers.Prod"];
    for (NSDictionary *entry in accounts) {
        NSString *identifier = entry[@"identifier"];
        if (!identifier.length || ![accountValue(@"Xcode-Username", identifier) isEqual:username]) continue;
        NSString *dsid = accountValue(@"Xcode-AlternateDSID", username);
        NSString *token = accountValue(@"Xcode-Token", username);
        if (!dsid.length || !token.length) break;
        return [xcodeClass(@"DVTDeveloperAccount") accountWithUsername:username alternateDSID:dsid token:token];
    }
    failWithError(@"Read Xcode account credentials", [NSError errorWithDomain:NSOSStatusErrorDomain code:errSecItemNotFound userInfo:nil]);
}

static NSArray *certificateTypes(NSObject *team) {
    NSObject *permissions = team.memberInformation.permissions;
    NSMutableArray *types = [NSMutableArray array];
    for (NSObject *type in [xcodeClass(@"DVTPortalCertificateType") allCertificateTypes]) {
        if ([permissions canCreateCertificatesOfType:type requiredRole:NULL]) [types addObject:type];
    }
    return types;
}

static NSArray *teamDetails(NSObject *account, NSArray *teams) {
    NSError *error = nil;
    NSObject *point = [xcodeClass(@"DVTFoundation.DVTAppStoreConnectExtensionPoint") shared];
    NSObject *extension = [point appStoreConnectExtensionAndReturnError:&error];
    if (!extension) failWithError(@"Load App Store Connect extension", error);
    NSObject *future = [extension actorForCredentialsProvider:account];
    NSObject *actor = future.result;
    if (!actor) failWithError(@"Load App Store Connect actor", future.error);

    // allTeamsAndRolesForAccount merges by ID. Copying DVTPortalTeam as an NSDictionary key leaves permissions pointing at the original.
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSObject *team in teams) {
        NSString *role = [actor userVisibleRolesForDeveloperTeamId:team.teamID].firstObject ?: team.memberInformation.roleDescription;
        result[team.teamID] = @{
            @"id": team.teamID, @"name": team.name, @"role": role ?: @"",
            @"kind": team.isFreeProvisioningTeam ? @"personal" : @"developer",
        };
    }
    for (NSString *teamID in actor.developerTeamIds) {
        if (result[teamID]) continue;
        NSString *role = [actor userVisibleRolesForDeveloperTeamId:teamID].firstObject;
        if (!role) continue;
        NSString *name = [actor teamNameFor:teamID error:NULL];
        if (!name) continue;
        result[teamID] = @{@"id": teamID, @"name": name, @"role": role, @"kind": @"appStoreConnect"};
    }
    return result.allValues;
}

static NSArray *certificates(NSObject *portal, NSObject *session, NSObject *team, NSObject *type, NSError **error) {
    Class contextualType = NSClassFromString(@"DVTPortalContextualCertificateType") ?: xcodeClass(@"DVTPortal.DVTPortalContextualCertificateType");
    NSObject *context = [[contextualType alloc] initWithType:type isManaged:NO];
    NSArray *specific = nil;
    NSArray *all = [portal portalCertificatesWithSession:session team:team type:context memberSpecificCertificates:&specific error:error];
    // IDEManageCertificatesItemSource prefers the current member's subset when Xcode supplies one.
    return specific ?: all;
}

static NSDictionary *certificateDetails(NSObject *type, NSObject *certificate, NSObject *local, BOOL canRevoke) {
    NSObject *serialNumber = (certificate ?: local).serialNumber;
    NSObject *item = [[xcodeClass(@"IDEManageCertificatesItem") alloc] initWithSerialNumber:serialNumber certificateType:type];
    [item updateWithPortalCertificate:certificate localCertificate:local];
    NSObject *signing = local ?: certificate.signingCertificate;
    return @{
        @"id": serialNumber.serialNumberString, @"type": type.identifier,
        @"typeName": type.name, @"name": signing.commonName ?: certificate.name ?: type.name,
        @"title": item.name ?: @"", @"creator": item.creator ?: @"",
        @"issued": @(item.dateCreated.timeIntervalSince1970),
        @"expires": @((certificate.expirationDate ?: signing.expirationDate).timeIntervalSince1970),
        @"status": @(item.state), @"canRevoke": @(canRevoke),
    };
}

static NSDictionary *manageCertificates(NSObject *session, NSObject *team, NSArray<NSString *> *args) {
    NSObject *portal = [xcodeClass(@"IDEProvisioningPortal") defaultPortal];
    NSArray *types = certificateTypes(team);
    if ([args[1] isEqual:@"certificates"]) {
        NSMutableDictionary *items = [NSMutableDictionary dictionary];
        NSMutableArray *creationTypes = [NSMutableArray array];
        NSString *warning = nil;
        NSObject *manager = [xcodeClass(@"DVTSigningCertificateManager") defaultCertificateManager];
        NSMutableDictionary *local = [NSMutableDictionary dictionary];
        for (NSObject *signing in manager.signingCertificates) {
            if (signing.serialNumber.serialNumberString.length) local[signing.serialNumber.serialNumberString] = signing;
            if (![signing.portalTeamID isEqual:team.teamID] || signing.isManaged) continue;
            NSObject *type = signing.portalCertificateType;
            if (!type || !signing.serialNumber.serialNumberString.length) continue;
            items[signing.serialNumber.serialNumberString] = certificateDetails(type, nil, signing, NO);
        }
        for (NSObject *type in types) {
            if (!type.isLegacyType) [creationTypes addObject:@{@"id": type.identifier, @"name": type.name}];
            NSError *error = nil;
            NSArray *remote = certificates(portal, session, team, type, &error);
            if (!remote) {
                if (!warning) warning = errorMessage([@"List certificates for " stringByAppendingString:type.identifier], error);
                continue;
            }
            BOOL canRevoke = [team.memberInformation.permissions canRevokeCertificatesOfType:type];
            for (NSObject *certificate in remote) {
                NSString *serial = certificate.serialNumber.serialNumberString;
                items[serial] = certificateDetails(type, certificate, local[serial], canRevoke);
            }
        }
        return @{@"items": items.allValues, @"creationTypes": creationTypes, @"warning": warning ?: NSNull.null};
    }
    NSError *error = nil;
    for (NSObject *type in types) {
        if (![type.identifier isEqual:args[4]]) continue;
        if ([args[1] isEqual:@"create"] && !type.isLegacyType) {
            if (![portal createAndInstallCertificateWithSession:session team:team type:type error:&error]) {
                failWithError(@"Create and install certificate", error);
            }
            return @{};
        }
        if ([args[1] isEqual:@"revoke"] && [team.memberInformation.permissions canRevokeCertificatesOfType:type]) {
            NSArray *remote = certificates(portal, session, team, type, &error);
            if (!remote) failWithError(@"List certificates", error);
            for (NSObject *certificate in remote) {
                if (![certificate.serialNumber.serialNumberString isEqual:args[5]]) continue;
                if (![certificate revokeWithSession:session error:&error]) failWithError(@"Revoke certificate", error);
                return @{};
            }
        }
    }
    fail(@"This certificate or certificate type is no longer available.");
}

static NSString * const profileDirectory = @"Library/Developer/Xcode/UserData/Provisioning Profiles";

static NSSet *installedProfiles(void) {
    NSMutableSet *installed = [NSMutableSet set];
    for (NSString *folder in @[profileDirectory, @"Library/MobileDevice/Provisioning Profiles"]) {
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:folder];
        NSError *error = nil;
        NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:&error];
        if (!files && error.code != NSFileReadNoSuchFileError) failWithError([@"List " stringByAppendingString:path], error);
        for (NSString *file in files) {
            if ([file.pathExtension isEqual:@"mobileprovision"] || [file.pathExtension isEqual:@"provisionprofile"]) {
                [installed addObject:file.stringByDeletingPathExtension.uppercaseString];
            }
        }
    }
    return installed;
}

// DVTPortalProfile already holds the signed file. Xcode's bulk installer waits for a main-queue callback after writing it.
static void installProfiles(NSArray *downloads) {
    NSString *directory = [NSHomeDirectory() stringByAppendingPathComponent:profileDirectory];
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:&error]) {
        failWithError([@"Create " stringByAppendingString:directory], error);
    }
    for (NSObject *profile in downloads) {
        NSData *data = profile.profileData;
        if (!data.length) {
            failWithError(@"Read provisioning profile", [[xcodeClass(@"IDEProvisioningPortal") defaultPortal] errorForMissingProfileData]);
        }
        Class provider = profile.profileType.portalPlatform.portalProgram.profileProvider.class;
        NSString *filename = [profile.UUID stringByAppendingPathExtension:[provider provisioningProfilePathExtension]];
        NSString *path = [directory stringByAppendingPathComponent:filename];
        if (![data writeToFile:path options:NSDataWritingAtomic error:&error]) {
            failWithError([@"Write " stringByAppendingString:path], error);
        }
    }
}

static NSDictionary *downloadManualProfiles(NSObject *session, NSObject *team) {
    NSError *error = nil;
    NSArray *profiles = [xcodeClass(@"DVTPortalProfile") profilesWithSession:session team:team error:&error];
    if (!profiles) failWithError(@"List provisioning profiles", error);
    NSObject *downloader = [xcodeClass(@"IDEProvisioningProfileBulkDownloader") defaultDownloader];
    NSSet *installed = installedProfiles();
    NSMutableArray *downloads = [NSMutableArray array];
    for (NSObject *profile in [downloader manualProfiles:profiles]) {
        if (!profile.isActive || [installed containsObject:profile.UUID.uppercaseString]) continue;
        if (![profile downloadWithSession:session error:&error]) failWithError(@"Download provisioning profile", error);
        [downloads addObject:profile];
    }
    if (downloads.count) installProfiles(downloads);
    return @{};
}

static NSDictionary *registerDevice(NSObject *session, NSObject *team, NSArray<NSString *> *args) {
    NSString *udid = args[4];
    NSString *name = args[5];
    NSString *platformID = args.count > 6 ? args[6] : @"com.apple.platform.iphoneos";
    NSObject *platform = [xcodeClass(@"DVTPlatform") platformForIdentifier:platformID];
    if (!platform) fail([NSString stringWithFormat:@"Unknown Xcode platform: %@", platformID]);
    Protocol *proto = objc_getProtocol("DVTPortalDevice");
    if (proto) class_addProtocol(RegisterPortalDevice.class, proto);
    RegisterPortalDevice *device = [RegisterPortalDevice new];
    device.identifier = udid;
    device.name = name;
    device.platform = platform;
    NSError *error = nil;
    if (![xcodeClass(@"DVTPortal.DeveloperAPIDevice") registerDevice:device session:session team:team error:&error]) {
        failWithError(@"Register device", error);
    }
    return @{};
}

static id run(NSArray<NSString *> *args) {
    NSString *command = args[1];
    NSObject *account = developerAccount(args[2]);
    NSError *error = nil;
    NSObject *session = [account servicesSessionWithError:&error];
    if (!session) failWithError(@"Open Xcode services session", error);
    NSArray *teams = [xcodeClass(@"DVTPortalTeam") teamsForSession:session error:&error];
    if (!teams) failWithError(@"DVTPortalTeam.teamsForSession", error);
    if ([command isEqual:@"teams"]) return teamDetails(account, teams);
    for (NSObject *team in teams) {
        if (![team.teamID isEqual:args[3]]) continue;
        if ([command isEqual:@"download"]) return downloadManualProfiles(session, team);
        if ([command isEqual:@"register"]) return registerDevice(session, team, args);
        return manageCertificates(session, team, args);
    }
    fail(@"This team is no longer available.");
}

int main(void) {
    @autoreleasepool {
        NSProcessInfo *process = NSProcessInfo.processInfo;
        NSArray<NSString *> *args = process.arguments;
        NSDictionary *lengths = @{@"teams": @3, @"certificates": @4, @"download": @4, @"create": @5, @"revoke": @6};
        BOOL validRegister = args.count >= 6 && args.count <= 7 && [args[1] isEqual:@"register"];
        if (args.count < 3 || (!validRegister && args.count != [lengths[args[1]] unsignedIntegerValue])) {
            fail(@"Invalid Xcode account command.");
        }
        NSString *contents = process.environment[@"DEVELOPER_DIR"].stringByDeletingLastPathComponent;
        NSString *path = [contents stringByAppendingPathComponent:@"Frameworks/IDEFoundation.framework/IDEFoundation"];
        void *framework = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (!framework) fail(@(dlerror()));
        if ([args[1] isEqual:@"teams"]) {
            // IDEInitialize registers the App Store Connect role provider only if its framework is already loaded.
            NSString *asc = [contents stringByAppendingPathComponent:@"SharedFrameworks/DVTAppStoreConnect.framework/DVTAppStoreConnect"];
            if (!dlopen(asc.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL)) fail(@(dlerror()));
        }
        BOOL (*initialize)(NSUInteger, NSError **) = dlsym(framework, "IDEInitialize");
        if (!initialize) fail(@(dlerror()));
        NSError *error = nil;
        if (!initialize(0, &error)) failWithError(@"IDEInitialize", error);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                @try {
                    NSError *error = nil;
                    NSData *output = [NSJSONSerialization dataWithJSONObject:run(args) options:0 error:&error];
                    if (!output) failWithError(@"Encode XcodeAccounts output", error);
                    [NSFileHandle.fileHandleWithStandardOutput writeData:output];
                    exit(0);
                } @catch (NSException *exception) {
                    fail([NSString stringWithFormat:@"%@: %@", exception.name, exception.reason]);
                }
            }
        });
        dispatch_main();
    }
}
