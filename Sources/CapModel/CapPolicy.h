#ifndef MAC_POWER_CAP_POLICY_H
#define MAC_POWER_CAP_POLICY_H

#include <stdint.h>

/* 离线规格。程序中不存在硬件写入或内核注册操作。
 * 输入必须由同一次原厂决策提供，不能用遥测还原。
 * valid 是本次输入已由提供者验证频表、簇身份及单位的标记。
 * 每次调用都需提供完整快照，调用者必须在同一同步域内完成读、裁剪与提交。 */
typedef struct {
  uint32_t e, p0, p1;
  uint32_t core_mask;
  uint32_t valid;
} MPFactoryChoice;

/* mode 接受 0 或 P 簇表中的任一 MHz 值。保留旧版两个命名常量供已有调用方使用。
 */
enum MPMode { MP_FACTORY = 0, MP_CAP_3096 = 3096, MP_CAP_3756 = 3756 };
enum MPReason {
  MP_NO_LIMIT,
  MP_APPLIED,
  MP_UNAVAILABLE,
  MP_INCOMPLETE,
  MP_REVOKED,
  MP_EXPIRED
};
typedef struct {
  uint64_t generation;
  uint64_t acquired, deadline;
  uint32_t mode, both_clusters, independent_input;
} MPCapLease;
typedef struct {
  uint64_t now, generation;
  uint32_t revoke, factory_priority_verified;
} MPContext;
typedef struct {
  MPFactoryChoice choice;
  enum MPReason reason;
} MPSimulatedResult;

MPSimulatedResult mp_simulate(MPFactoryChoice original, MPCapLease lease,
                              MPContext context);
#endif
