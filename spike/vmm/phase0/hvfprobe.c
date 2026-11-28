#include <Hypervisor/Hypervisor.h>
#include <stdio.h>
#include <sys/mman.h>
int main(void) {
    hv_return_t a = hv_vm_create(NULL);
    hv_return_t b = hv_vm_create(NULL);
    printf("first hv_vm_create: 0x%x, second in the same process: 0x%x (HV_BUSY=0x%x)\n", a, b, HV_BUSY);
    // partial protect and odd alignments
    void *m = mmap(NULL, 1 << 26, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    printf("map 64M: 0x%x\n", hv_vm_map(m, 0x40000000, 1 << 26, HV_MEMORY_READ | HV_MEMORY_WRITE));
    printf("map at 4K-aligned (not 16K) ipa: 0x%x\n", hv_vm_map((char *)m, 0x50001000, 16384, HV_MEMORY_READ));
    printf("protect one 16K page: 0x%x\n", hv_vm_protect(0x40000000 + 16384, 16384, HV_MEMORY_READ));
    printf("protect 4K (sub-page): 0x%x\n", hv_vm_protect(0x40000000, 4096, HV_MEMORY_READ));
    printf("unmap middle 16K of the mapping: 0x%x\n", hv_vm_unmap(0x40000000 + 32768, 16384));
    printf("map over an already mapped range: 0x%x\n", hv_vm_map(m, 0x40000000, 16384, HV_MEMORY_READ));
    uint32_t ipa = 0; hv_vm_config_t c = hv_vm_config_create();
    hv_vm_config_get_max_ipa_size(&ipa); printf("max ipa bits: %u\n", ipa);
    hv_vm_config_get_default_ipa_size(&ipa); printf("default ipa bits: %u\n", ipa);
    (void)c;
    return 0;
}
