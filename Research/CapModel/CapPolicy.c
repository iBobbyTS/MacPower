#include "CapPolicy.h"
#include "../../Sources/ClusterFrequencies.h"

/* 只计算期望值。失效表示没有附加条件，不能把历史值当成一条新请求发回去。 */
MPSimulatedResult mp_simulate(MPFactoryChoice original, MPCapLease lease,
                              MPContext ctx) {
  MPSimulatedResult result = {original, MP_NO_LIMIT};
  if (lease.mode == MP_FACTORY)
    return result;
  if (ctx.factory_priority_verified != 1 || lease.independent_input != 1) {
    result.reason = MP_UNAVAILABLE;
  } else if (lease.both_clusters != 1 || original.valid != 1 ||
             !mpIsClusterFrequency(lease.mode, 1)) {
    result.reason = MP_INCOMPLETE;
  } else if (ctx.revoke || !ctx.generation ||
             ctx.generation != lease.generation) {
    result.reason = MP_REVOKED;
  } else if (ctx.now < lease.acquired || ctx.now >= lease.deadline ||
             lease.acquired >= lease.deadline) {
    result.reason = MP_EXPIRED;
  } else {
    if (original.p0 > lease.mode)
      result.choice.p0 = lease.mode;
    if (original.p1 > lease.mode)
      result.choice.p1 = lease.mode;
    result.reason = MP_APPLIED;
  }
  return result;
}
