// Run only against an approved local build. Sign this test ad hoc with the
// app identifier. No hardware requests: the only operation is "check".
#import "../Sources/Helper/Service.h"
#import <xpc/xpc.h>
int main(void) {
    xpc_connection_t c=xpc_connection_create_mach_service(MP_SERVICE,NULL,XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    xpc_connection_set_event_handler(c,^(xpc_object_t event){ (void)event; });
    xpc_connection_resume(c);
    xpc_object_t m=xpc_dictionary_create(NULL,NULL,0);
    xpc_dictionary_set_int64(m,"protocol",MP_PROTOCOL);
    xpc_dictionary_set_string(m,"operation","check");
    xpc_dictionary_set_string(m,"endpoint","");
    xpc_dictionary_set_value(m,"values",xpc_array_create(NULL,0));
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block int result=1;
    xpc_connection_send_message_with_reply(c,m,dispatch_get_global_queue(0,0),^(xpc_object_t r){
        if (r==XPC_ERROR_CONNECTION_INTERRUPTED || r==XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT) result=0;
        puts(xpc_copy_description(r));
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC))) return 2;
    return result;
}
