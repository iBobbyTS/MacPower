#include <mach/mach.h>
#include <mach/processor_info.h>
static unsigned liveMask(void){
 mach_msg_type_number_t words=0;
 natural_t count=0;
 processor_info_array_t data=NULL;
 host_t h=mach_host_self();
 kern_return_t kr=host_processor_info(h,PROCESSOR_BASIC_INFO,&count,&data,&words);
 mach_port_deallocate(mach_task_self(),h);
 if(kr!=KERN_SUCCESS||!data)return 0;
 unsigned mask=0;
 if(count==14 && words==count*PROCESSOR_BASIC_INFO_COUNT){
  processor_basic_info_t entries=(processor_basic_info_t)data;
  for(unsigned j=0;j<count;j++){
   int slot=entries[j].slot_num;
   if(slot>=0 && slot<14 && entries[j].running) mask|=1u<<slot;
  }
 }
 vm_deallocate(mach_task_self(),(vm_address_t)data,words*sizeof(integer_t));
 return mask;
}
