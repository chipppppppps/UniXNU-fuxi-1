/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#ifndef SHENG_APPS_SMMU_LOCK_H
#define SHENG_APPS_SMMU_LOCK_H
extern "C" bool sm8550_apps_smmu_lock(void);
extern "C" void sm8550_apps_smmu_unlock(void);
class AppsSmmuLock {
    bool held;
public:
    AppsSmmuLock() : held(sm8550_apps_smmu_lock()) {}
    ~AppsSmmuLock() {if (held) sm8550_apps_smmu_unlock();}
    bool transfer() {bool owned = held; held = false; return owned;}
    bool ready() const {return held;}
    AppsSmmuLock(const AppsSmmuLock &) = delete;
    AppsSmmuLock &operator=(const AppsSmmuLock &) = delete;
};
#endif
