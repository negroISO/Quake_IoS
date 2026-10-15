/* Build with code/ios/q3_pbr.c; pass materials.json and its asset root. */
#include "q3_pbr.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
int q3_pbr_cvar_enabled(void) { return 1; }
int main(int argc, char **argv) {
    assert(argc == 3);
    assert(q3_pbr_table_load(argv[1], argv[2]) > 900);
    assert(q3_pbr_lookup_by_name("textures/base_floor/clangdark") == NULL);
    assert(q3_pbr_lookup_by_name("textures/base_floor/clangdark.tga") == NULL);
    assert(q3_pbr_lookup_by_name("textures/base_floor/clangdark_ow") != NULL);
    assert(q3_pbr_lookup_by_name("textures/base_floor/clangdark_ow2") != NULL);
    const q3_pbr_material_t *wall = q3_pbr_lookup_by_name("textures/gothic_block/gkc19a");
    assert(wall && fabsf(wall->displace_in - 0.04f) < 1e-6f &&
           fabsf(wall->displace_out - 0.04f) < 1e-6f);
    puts("PASS: clean floor uses original texture; damaged variants and accepted wall depth retained");
}
