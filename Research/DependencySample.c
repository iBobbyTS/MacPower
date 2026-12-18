/*
 * 仅供 kmutil 离线比较库依赖。无 IOService、用户客户端、回调或硬件操作。
 * 每个样本都保留同一项公共 KPI 引用。额外符号只有只读的链接引用，
 * 没有调用代码，也不声明任何驱动的内部布局。
 */
#include <mach/kmod.h>
#include <mach/mach_time.h>

#if defined(EXTRA_REFERENCE)
extern const unsigned char dependency_symbol __asm__(EXTRA_REFERENCE);
__attribute__((used)) const void *const dependency_reference = &dependency_symbol;
#endif

static kern_return_t diagnostic_start(kmod_info_t *info, void *opaque) {
  (void)info;
  (void)opaque;
  (void)mach_absolute_time();
  // 没有运行期功能，若误用则拒绝启动。
  return KERN_FAILURE;
}
static kern_return_t diagnostic_stop(kmod_info_t *info, void *opaque) {
  (void)info;
  (void)opaque;
  return KERN_SUCCESS;
}
#define DECLARE_SAMPLE(id) KMOD_EXPLICIT_DECL(id, "1.0", diagnostic_start, diagnostic_stop)
DECLARE_SAMPLE(SAMPLE_ID)
