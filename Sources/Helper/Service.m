#import "Service.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <xpc/xpc.h>
#import "ModeProgram.h"

NSString *MPModeProgram(void) { return @MP_MODE_PROGRAM; }

// Both peers pin the leaf of their own running image, never a file supplied by the caller.
static bool requirePeer(xpc_connection_t connection, NSString *identifier) {
    SecCodeRef selfCode = NULL;
    CFDictionaryRef info = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags,&selfCode)) return false;
    OSStatus result = SecCodeCopySigningInformation(selfCode,kSecCSSigningInformation,&info);
    CFRelease(selfCode);
    if (result) return false;
    NSDictionary *details = CFBridgingRelease(info);
    NSArray *certs = details[(__bridge NSString *)kSecCodeInfoCertificates];
    if (!certs.count) return false;
    NSData *der = CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)certs.firstObject));
    if (!der.length) return false;
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(der.bytes,(CC_LONG)der.length,digest);
    NSMutableString *rule = [NSMutableString stringWithFormat:@"identifier \"%@\" and certificate leaf = H\"",identifier];
    for (size_t i=0; i<sizeof digest; i++) [rule appendFormat:@"%02x",digest[i]];
    [rule appendString:@"\""];
    return xpc_connection_set_peer_code_signing_requirement(connection,rule.UTF8String)==0;
}

#ifndef MP_DAEMON
BOOL MPRequest(NSString *operation,NSString *endpoint,NSArray<NSNumber *> *values,
               void (^completion)(int,NSString *)) {
    xpc_connection_t c=xpc_connection_create_mach_service(MP_SERVICE,NULL,XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!c || !requirePeer(c,@MP_SERVICE)) return NO;
    xpc_connection_set_event_handler(c,^(xpc_object_t event){ (void)event; });
    xpc_connection_resume(c);
    xpc_object_t m=xpc_dictionary_create(NULL,NULL,0);
    xpc_dictionary_set_int64(m,"protocol",MP_PROTOCOL);
    xpc_dictionary_set_string(m,"operation",operation.UTF8String);
    xpc_dictionary_set_string(m,"endpoint",endpoint.UTF8String);
    xpc_object_t args=xpc_array_create(NULL,0);
    for (NSNumber *v in values) xpc_array_set_int64(args,XPC_ARRAY_APPEND,v.longLongValue);
    xpc_dictionary_set_value(m,"values",args);
    xpc_connection_send_message_with_reply(c,m,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(xpc_object_t r){
        const char *trace=xpc_get_type(r)==XPC_TYPE_DICTIONARY ? xpc_dictionary_get_string(r,"trace") : NULL;
        if (trace && xpc_connection_get_euid(c)==0 && xpc_dictionary_get_int64(r,"protocol")==MP_PROTOCOL)
            completion((int)xpc_dictionary_get_int64(r,"status"),@(trace));
        else completion(90,@"Helper 连接或签名校验失败");
        xpc_connection_cancel(c);
    });
    return YES;
}
#else
#import <mach-o/getsect.h>
#import <mach-o/ldsyms.h>
#import <sys/stat.h>
#import <pwd.h>
#import <unistd.h>

// The supervised worker is part of the signed image. Never execute a file from
// an app or path the connected user can replace. Only root can access this copy.
static NSString *stageWorker(void) {
    unsigned long length=0;
    const uint8_t *bytes=getsectiondata(&_mh_execute_header,"__TEXT","__mpworker",&length);
    if (!bytes || length<MP_WORKER_SIZE) return nil;
    char temp[]="/private/var/run/macpower.XXXXXXXX";
    if (!mkdtemp(temp)) return nil;
    NSString *path=[@(temp) stringByAppendingPathComponent:@"controller"];
    int fd=open(path.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0500);
    bool ok=fd>=0 && write(fd,bytes,MP_WORKER_SIZE)==MP_WORKER_SIZE;
    if (fd>=0 && close(fd)) ok=false;
    if (ok) return path;
    unlink(path.fileSystemRepresentation);
    rmdir(temp);
    return nil;
}

static int run(NSString *op,NSString *endpoint,NSArray<NSNumber *> *values,uid_t uid,pid_t pid,
               NSString **trace) {
    if ([op isEqual:@"check"] && !values.count && !endpoint.length) {
        *trace=[NSString stringWithFormat:@"root=%d pid=%d protocol=%d",geteuid(),getpid(),MP_PROTOCOL];
        return 0;
    }
    BOOL domain=[op isEqual:@"domains"];
    if ((!domain && ![op isEqual:@"ac"]) || values.count!=(domain?6:2) ||
        values[0].integerValue<3 || values[0].integerValue>10) return 64;
    NSString *pattern=domain?@"^mp-[A-F0-9-]{20}/s$":@"^MacPower-[A-F0-9-]{36}$";
    NSString *tail=domain?[endpoint.stringByDeletingLastPathComponent.lastPathComponent stringByAppendingPathComponent:endpoint.lastPathComponent]:endpoint.lastPathComponent;
    struct stat st;
    NSString *folder=domain?endpoint.stringByDeletingLastPathComponent:endpoint;
    if (![endpoint hasPrefix:@"/var/folders/"] && ![endpoint hasPrefix:@"/private/var/folders/"]) return 64;
    if ([tail rangeOfString:pattern options:NSRegularExpressionSearch].location!=0 ||
        lstat(folder.fileSystemRepresentation,&st) || !S_ISDIR(st.st_mode) ||
        st.st_uid!=uid || (st.st_mode&077)) return 64;
    NSTask *task=[NSTask new];
    task.environment=@{@"PATH":@"/usr/bin:/bin:/usr/sbin:/sbin",@"LC_ALL":@"C"};
    task.standardInput=NSFileHandle.fileHandleWithNullDevice;
    NSPipe *pipe=[NSPipe pipe];
    task.standardOutput=pipe;
    task.standardError=pipe;
    NSString *worker=nil;
    if (domain) {
        struct passwd *user=getpwuid(uid);
        if (!user || !user->pw_dir) return 64;
        NSString *log=[@(user->pw_dir) stringByAppendingPathComponent:@"Library/Logs/MacPower"];
        worker=stageWorker();
        if (!worker) return 67;
        task.executableURL=[NSURL fileURLWithPath:worker];
        task.arguments=@[endpoint,@(pid).stringValue,@(uid).stringValue,values[0].stringValue,
                         values[1].stringValue,log,values[2].stringValue,values[3].stringValue,
                         values[4].stringValue,values[5].stringValue];
    } else {
        if (values[1].integerValue!=0 && values[1].integerValue!=2) return 64;
        task.executableURL=[NSURL fileURLWithPath:@"/bin/sh"];
        task.arguments=@[@"-c",MPModeProgram(),@"macpower",endpoint,values[1].stringValue,values[0].stringValue];
    }
    BOOL started=[task launchAndReturnError:nil];
    if (worker) {
        unlink(worker.fileSystemRepresentation);
        rmdir(worker.stringByDeletingLastPathComponent.fileSystemRepresentation);
    }
    if (!started) return 67;
    NSData *out=pipe.fileHandleForReading.readDataToEndOfFile;
    [task waitUntilExit];
    int status=task.terminationReason==NSTaskTerminationReasonExit?task.terminationStatus:91;
    NSString *body=[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"";
    *trace=domain?[body stringByAppendingFormat:@"\ndomain_status %d",status]:body;
    return status;
}

static BOOL busy;
static unsigned idle;
static void expire(void) {
    unsigned token=++idle;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if (!busy && token==idle) exit(0);
    });
}
static void handle(xpc_connection_t peer,xpc_object_t m) {
    if (xpc_get_type(m)!=XPC_TYPE_DICTIONARY) return;
    xpc_object_t reply=xpc_dictionary_create_reply(m);
    if (!reply) return;
    uid_t uid=xpc_connection_get_euid(peer);
    pid_t pid=xpc_connection_get_pid(peer);
    struct stat console;
    const char *op=xpc_dictionary_get_string(m,"operation");
    const char *path=xpc_dictionary_get_string(m,"endpoint");
    xpc_object_t args=xpc_dictionary_get_value(m,"values");
    BOOL valid=uid>0 && pid>1 && !stat("/dev/console",&console) && uid==console.st_uid &&
        xpc_dictionary_get_int64(m,"protocol")==MP_PROTOCOL && op && path &&
        args && xpc_get_type(args)==XPC_TYPE_ARRAY && xpc_array_get_count(args)<=6;
    NSMutableArray *values=[NSMutableArray array];
    for (size_t i=0;valid && i<xpc_array_get_count(args);i++) {
        valid=xpc_get_type(xpc_array_get_value(args,i))==XPC_TYPE_INT64;
        [values addObject:@(xpc_array_get_int64(args,i))];
    }
    xpc_dictionary_set_int64(reply,"protocol",MP_PROTOCOL);
    if (!valid || busy) {
        xpc_dictionary_set_int64(reply,"status",busy?75:64);
        xpc_dictionary_set_string(reply,"trace","request refused");
        xpc_connection_send_message(peer,reply);
        return;
    }
    busy=YES;
    NSString *operation=@(op), *endpoint=@(path);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        @autoreleasepool {
            NSString *trace=@"";
            int status=run(operation,endpoint,values,uid,pid,&trace);
            xpc_dictionary_set_int64(reply,"status",status);
            xpc_dictionary_set_string(reply,"trace",trace.UTF8String);
            dispatch_async(dispatch_get_main_queue(),^{
                busy=NO;
                xpc_connection_send_message(peer,reply);
                expire();
            });
        }
    });
}
int main(void) {
    @autoreleasepool {
        if (geteuid()!=0) return 77;
        xpc_connection_t listener=xpc_connection_create_mach_service(MP_SERVICE,dispatch_get_main_queue(),XPC_CONNECTION_MACH_SERVICE_LISTENER);
        if (!listener || !requirePeer(listener,@MP_APP)) return 76;
        xpc_connection_set_event_handler(listener,^(xpc_object_t peer){
            if (xpc_get_type(peer)!=XPC_TYPE_CONNECTION) return;
            xpc_connection_set_target_queue(peer,dispatch_get_main_queue());
            xpc_connection_set_event_handler(peer,^(xpc_object_t m){ handle(peer,m); });
            xpc_connection_resume(peer);
        });
        xpc_connection_resume(listener);
        expire();
        dispatch_main();
    }
}
#endif
