#import <Foundation/Foundation.h>
#import <LibSwiptermDarwinWorker/darwin_worker.h>
#import <dlfcn.h>
#import <xpc/xpc.h>

// Swipterm/Darwin/DarwinExtension.swift declares both as well.
@protocol DarwinWorkerService
- (void)appGroupsWithReply:(void (^)(NSArray<NSString *> *))reply;
- (void)runWithMessage:(xpc_object_t)message;
@end

@protocol DarwinWorkerHost
- (void)workerDidStart;
@end

@interface NSExtensionContext (DarwinWorker)
- (NSXPCConnection *)_auxiliaryConnection;
- (instancetype)initWithInputItems:(NSArray *)items
                  listenerEndpoint:(NSXPCListenerEndpoint *)endpoint
                       contextUUID:(NSUUID *)uuid;
@end

@interface DarwinWorkerContext : NSExtensionContext
@property(nonatomic, readonly) NSXPCListenerEndpoint *endpoint;
@end

@implementation DarwinWorkerContext

- (instancetype)initWithInputItems:(NSArray *)items
                  listenerEndpoint:(NSXPCListenerEndpoint *)endpoint
                       contextUUID:(NSUUID *)uuid {
    if ((self = [super initWithInputItems:items listenerEndpoint:nil contextUUID:uuid])) {
        _endpoint = endpoint;
    }
    return self;
}

@end

static NSArray<NSString *> *app_groups(void) {
    CFTypeRef (*create)(CFAllocatorRef) = dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    CFTypeRef (*copy)(CFTypeRef, CFStringRef, CFErrorRef *) = dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    if (!create || !copy) {
        return @[];
    }
    id task = CFBridgingRelease(create(NULL));
    NSArray<NSString *> *groups = CFBridgingRelease(
        copy((__bridge CFTypeRef)task, CFSTR("com.apple.security.application-groups"), NULL));
    NSPredicate *accessible = [NSPredicate predicateWithBlock:^BOOL(NSString *group, NSDictionary *bindings) {
        return [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group] != nil;
    }];
    return [groups filteredArrayUsingPredicate:accessible] ?: @[];
}

@interface DarwinWorker : NSObject <NSExtensionRequestHandling, DarwinWorkerService>
@property(nonatomic) NSXPCConnection *connection;
@end

@implementation DarwinWorker

- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    self.connection = context._auxiliaryConnection;
    if (!self.connection && [context isKindOfClass:DarwinWorkerContext.class]) {
        NSXPCListenerEndpoint *endpoint = ((DarwinWorkerContext *)context).endpoint;
        self.connection = endpoint ? [[NSXPCConnection alloc] initWithListenerEndpoint:endpoint] : nil;
    }
    if (!self.connection) {
        _exit(1);
    }
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(DarwinWorkerService)];
    [interface setXPCType:XPC_TYPE_DICTIONARY
              forSelector:@selector(runWithMessage:)
            argumentIndex:0
                  ofReply:NO];
    self.connection.exportedInterface = interface;
    self.connection.exportedObject = self;
    self.connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(DarwinWorkerHost)];
    self.connection.invalidationHandler = ^{
        _exit(0);
    };
    [self.connection resume];
    [self.connection.remoteObjectProxy workerDidStart];
}

- (void)appGroupsWithReply:(void (^)(NSArray<NSString *> *))reply {
    reply(app_groups());
}

- (void)runWithMessage:(xpc_object_t)message {
    mach_port_t bootstrap = xpc_dictionary_copy_mach_send(message, "bootstrap");
    // Unlike a block of the main queue, one of the run loop leaves the queue to the programs that run in it.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, ^{
        darwin_worker_run(bootstrap);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

@end
