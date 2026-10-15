#!/usr/bin/env python3
"""Exercise the production C validation helpers against real temporary files."""
from pathlib import Path
import subprocess, tempfile
root = Path(__file__).resolve().parents[2]
source = (root / 'code/ios/metal_renderer_stub.c').read_text()
helpers = source[source.index('static qboolean PBRPathExists('):source.index('static qhandle_t RegisterTexture(')]
program = r'''
#include <assert.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/stat.h>
#include "q3_pbr.h"
typedef int qboolean;
#define qfalse 0
#define qtrue 1
typedef struct { const void *pbrUsableMaterial; } metalTexture_t;
static int probes;
static int counted_stat(const char *p, struct stat *s) { ++probes; return stat(p,s); }
#define stat(p,s) counted_stat(p,s)
''' + helpers + r'''
int main(int argc, char **argv) {
    assert(argc == 2);
    metalTexture_t tex = {0};
    q3_pbr_material_t first = {0}, replacement = {0}, scalar = {0};
    first.albedo = argv[1]; replacement.height = argv[1];
    assert(!PBRTextureMaterialUsable(&tex, NULL));
    assert(!PBRTextureMaterialUsable(&tex, &first));
    int before = probes;
    assert(!PBRTextureMaterialUsable(&tex, &first));
    assert(probes > before); /* Missing assets must remain retryable. */
    FILE *f = fopen(argv[1], "wb"); assert(f); fputc(1,f); fclose(f);
    assert(PBRTextureMaterialUsable(&tex, &first));
    before = probes;
    for (int i=0;i<10000;i++) assert(PBRTextureMaterialUsable(&tex, &first));
    assert(probes == before); /* Steady state must issue no filesystem calls. */
    assert(PBRTextureMaterialUsable(&tex, &replacement));
    assert(probes > before); /* A new material must be checked independently. */
    assert(unlink(argv[1]) == 0);
    tex.pbrUsableMaterial = NULL; /* GetRefAPI / vid_restart invalidation. */
    assert(!PBRTextureMaterialUsable(&tex, &replacement));
    assert(PBRTextureMaterialUsable(&tex, &scalar));
    puts("PASS: missing-to-present retry, 10,000 cached queries, material replacement, restart invalidation, scalar-only material");
}
'''
with tempfile.TemporaryDirectory(prefix='q3-pbr-validation-') as d:
    d = Path(d); (d/'test.c').write_text(program)
    subprocess.run(['clang','-std=c11','-Wall','-Wextra','-Werror','-I',str(root/'code/ios'),str(d/'test.c'),'-o',str(d/'test')],check=True)
    subprocess.run([str(d/'test'),str(d/'asset.dds')],check=True)
