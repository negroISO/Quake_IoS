/*
=============================================================================

Metal Renderer Stub - Quake Frontend / Metal Backend

This file implements the translation layer between Quake III's CPU-side
renderer and Apple's Metal GPU pipeline.

Architecture:
    Quake frontend:
        - parse shader scripts
        - build stage lists
        - preserve GLS blend/depth/cull semantics

    Metal backend:
        - translate stage state into Metal draw commands
        - bind textures and buffers
        - execute draw calls

Rules:
    - Do not add shader-name-specific fixes.
    - Do not add hardcoded visual tweaks.
    - Do not merge, skip, or reorder stages for convenience.
    - Cull is shader-level.
    - Lightmap is a real stage.
    - Blend must converge on srcBlend/dstBlend passthrough, not compressed modes.

If a visual issue exists, fix the generic mismatch against ioq3/Kenny behavior.

=============================================================================
*/

#include "../qcommon/q_shared.h"
#include "../qcommon/qfiles.h"
#include "../client/client.h"
#include "../renderercommon/tr_public.h"
#include "../renderer/tr_common.h"
#include "../clean_frontend/q3_stage.h"
#include "metal_renderer_shared.h"
#include "ios_local.h"
#include "q3_pbr.h"
#include <os/log.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <os/proc.h>
#include <sys/sysctl.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <sys/stat.h>   /* GetRefAPI PBR bundle-path probe */
#if defined(DEBUG) && DEBUG
#include <pthread.h>
#endif

#if defined(DEBUG) && DEBUG
static pthread_once_t s_diagShaderTimeOnce = PTHREAD_ONCE_INIT;
static qboolean s_diagShaderTimeEnabled = qfalse;
static float s_diagShaderTime = 0.0f;

static void InitializeDiagnosticShaderTime(void) {
    const char *value = getenv("Q3_DIAG_SHADER_TIME");
    char *end = NULL;
    int savedErrno = errno;
    float parsed;
    if (value == NULL) {
        fprintf(stderr, "[Q3-DIAG-TIME] override=disabled source=live\n");
        errno = savedErrno;
        return;
    }
    errno = 0;
    parsed = strtof(value, &end);
    if (end == value || *end != '\0' || errno == ERANGE ||
        !isfinite(parsed) || parsed < 0.0f) {
        fprintf(stderr, "[Q3-DIAG-TIME] override=disabled reason=invalid-Q3_DIAG_SHADER_TIME source=live\n");
    } else {
        s_diagShaderTime = parsed;
        s_diagShaderTimeEnabled = qtrue;
        fprintf(stderr, "[Q3-DIAG-TIME] override=enabled shaderTime=%.9g hex=%a\n",
                (double)parsed, (double)parsed);
    }
    errno = savedErrno;
}
#endif

/* Freeze material animation only. Preserve the caller's exact float when the
 * diagnostic is absent, invalid, or compiled out; never change engine clocks. */
float Q3MetalRenderer_DiagnosticShaderTime(float liveTime) {
#if defined(DEBUG) && DEBUG
    pthread_once(&s_diagShaderTimeOnce, InitializeDiagnosticShaderTime);
    if (s_diagShaderTimeEnabled) return s_diagShaderTime;
#endif
    return liveTime;
}

/* Cached miss marker for metalTexture_t.pbrMaterial. Valid material pointers
 * come from q3_pbr's heap-backed tables and are never address 1. */
#define Q3_PBR_MATERIAL_MISS_SENTINEL ((const q3_pbr_material_t *)(uintptr_t)1)

static qboolean Q3PBRMaterialIsMissSentinel(const q3_pbr_material_t *m) {
    return ((uintptr_t)m) == (uintptr_t)Q3_PBR_MATERIAL_MISS_SENTINEL;
}

/* Append a line to Documents/q3_diag.log inside the app sandbox.
 * Catalyst launched directly from scripts may expose HOME as the real user
 * home, which is sandbox-denied. Prefer CFFIXED_USER_HOME when present; it
 * points at ~/Library/Containers/<bundle>/Data on Catalyst and the app
 * container on iOS. */
static void Q3_FileLogf(const char *fmt, ...) {
    static char path[1024] = {0};
    if (path[0] == '\0') {
        char docs[1024];
        const char *home = getenv("CFFIXED_USER_HOME");
        if (home == NULL || home[0] == '\0') home = getenv("HOME");
        if (home == NULL || home[0] == '\0') home = ".";
        snprintf(docs, sizeof(docs), "%s/Documents", home);
        mkdir(docs, 0755);
        snprintf(path, sizeof(path), "%s/q3_diag.log", docs);
    }
    FILE *f = fopen(path, "a");
    if (!f) {
        /* Direct Catalyst launches can still inherit HOME=/Users/<name>.
         * Fall back to the known app-group container path used by the runner. */
        const char *home = getenv("HOME");
        if (home != NULL && home[0] != '\0') {
            char docs[1024];
            snprintf(docs, sizeof(docs), "%s/Library/Containers/com.quake3ios.rt/Data/Documents", home);
            mkdir(docs, 0755);
            snprintf(path, sizeof(path), "%s/q3_diag.log", docs);
            f = fopen(path, "a");
        }
    }
    if (!f) {
        static int warned = 0;
        if (!warned) {
            warned = 1;
            fprintf(stderr, "[Q3-DIAG] q3_diag fopen failed path=%s errno=%d\n", path, errno);
        }
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

#define Q3_OSLOG(fmt, ...) do { \
    os_log(OS_LOG_DEFAULT, "[Q3] " fmt, ##__VA_ARGS__); \
    Q3_FileLogf("[Q3] " fmt, ##__VA_ARGS__); \
} while (0)

#define LL(x) x=LittleLong(x)

#define Q3_METAL_MAX_VERTICES 65536
/* Raised 2026-06-09 from 8192 → 32768. q3dm11 emits 15344 world draws,
 * silently truncated at 8192 caused missing geometry. 32768 covers all
 * shipped maps with margin; per-cmd cost ≈ static array growth is acceptable
 * on iPad M4 (cmd struct ~96 bytes → ~3 MB resident). Keep as static to
 * avoid realloc plumbing touching every accessor; revisit if a future map
 * exceeds this. */
#define Q3_METAL_MAX_DRAWS 65536
#define Q3_METAL_MAX_TEXTURES 4096
#define Q3_METAL_MAX_MODELS 1024
#define Q3_METAL_MAX_REFENTITIES 1024

typedef struct {
    qboolean inUse;
    qboolean isWhite;
    qboolean failed;
    qboolean isLightmap;
    uint32_t generation;
    qhandle_t handle;
    int width;
    int height;
    byte *rgbaBytes;
    char name[MAX_QPATH];
    int blendMode; /* 0=opaque, 1=alpha-add, 2=alpha, 3=filter,
                    * 4=subtract, 5=full-add; propagated from the
                    * shader-map entry that resolved this texture. */
    int alphaFunc; /* 0=none, 1=GT0, 2=GE128, 3=LT128 */
    int tcGenEnv;  /* 1 if the resolved shader uses `tcGen environment`
                    * (chrome/reflective like powerups/quad, shell shaders).
                    * Entity pipeline reads this to switch UV generation
                    * from mesh ST to the reflection formula. */
    int rgbGen;    /* 0=identity, 1=vertex, 2=lightingDiffuse, 3=wave,
                    * 7=identityLighting.
                    * Stored per-texture so the entity fragment can skip
                    * the baked-in Lambert color for chrome shells that
                    * upstream treats as full-bright (CGEN_IDENTITY). */
    int rgbGenExplicit; /* true when the shader authored an rgbGen token.
                         * Distinguishes explicit rgbGen identity from the
                         * parser's zero-initialized default/no-directive
                         * path used by ordinary lit MD3 skins. */
    int alphaGen;  /* 0=identity (force alpha 1.0), 1=vertex, 3=wave.
                    * Parallels rgbGen and matches upstream AGEN_IDENTITY,
                    * which overrides vertex alpha with 255 so stages that
                    * opt into identity alpha stay opaque regardless of
                    * the entity shaderRGBA alpha channel. */
    /* Stage 0 rgbGen wave parameters — only meaningful when rgbGen == 3.
     * Copied from the shader-map so the entity fragment can evaluate the
     * glow wave per frame. rgbWaveFunc selects the waveform shape
     * (1=sin, 2=triangle, 3=square, 4=sawtooth, 5=inverse_sawtooth). */
    int rgbWaveFunc;
    float rgbWaveBase;
    float rgbWaveAmp;
    float rgbWavePhase;
    float rgbWaveFreq;
    /* Stage 0 alphaGen wave parameters — mirrors rgbWave* and is
     * consumed when alphaGen == 3. */
    int alphaWaveFunc;
    float alphaWaveBase;
    float alphaWaveAmp;
    float alphaWavePhase;
    float alphaWaveFreq;
    /* rgbGen const (CGEN_CONST): static RGB tint multiplied against the
     * texel when rgbGen == 4. Copied from stage[0].rgbConstColor. */
    float rgbConstColor[3];
    /* alphaGen const: static alpha multiplier when alphaGen == 4.
     * Default 1.0 (no-op). */
    float alphaConst;
    /* Stage 0 tcMod chain, copied from the resolved shader-map entry at
     * registration time. Entity pipeline propagates to Swift so the
     * fragment shader can apply scroll/rotate after tcGen env — matches
     * ioquake3's RB_CalcScrollTexCoords + RB_CalcRotateTexCoords order. */
    int tcModCount;
    Q3TcMod tcMods[Q3_MAX_TCMODS];
    /* Stage 0 `clampmap` directive: 0=repeat (default `map`), 1=clamp
     * (`clampmap`). Read by EntityFlagsForTexture; entity draws bind
     * uiSamplerState (.clampToEdge) when set, worldSamplerState
     * (.repeat) when clear. Caveat: this is stamped per-texture from
     * stage 0, so a texture used by both a `map` stage and a `clampmap`
     * stage in different shaders will reflect whichever shader
     * registered last. Acceptable for current Q3 content where wrap mode
     * is texture-content driven (dlight discs always clampmap, scrolling
     * patterns always map). Full per-stage routing would also write the
     * flag at entity-emit time from the stage that produced the draw,
     * but the helper-based path keeps EntityFlagsForTexture self-
     * contained for now. */
    int wrapClampMode;
    int polygonOffset; /* Shader-level `polygonOffset`; used by decals/marks. */
    /* deformVertexes wave (stage 0) — propagated to entity draws via
     * Q3MetalRenderer_GetTextureInfo so chrome shell shaders (powerups/
     * quad, quadWeapon, regen, battlesuit) apply the proper normal-axis
     * vertex offset. Without this the shell shader renders at the gun
     * model's exact position and collapses inside the silhouette;
     * canonical powerups/quadWeapon uses base=0.5 → +0.5 unit halo,
     * powerups/quad uses base=3.0 → +3 unit halo. func==0 → no deform. */
    int deformWaveFunc;
    float deformWaveDiv;
    float deformWaveBase;
    float deformWaveAmp;
    float deformWavePhase;
    float deformWaveFreq;
    /* PBR Phase 1: when r_pbrMaterials is on and the loaded pixels'
     * XXH3_64bits hash matches an entry in the RTX Remix mod's
     * mod.usda manifest, pbrMaterial points at the resolved material
     * record. Swift consumes this via Q3MetalRenderer_GetPBRMaterial
     * to lazy-load DDS textures and bind them to the PBR fragment
     * shader. NULL when unknown/no registration hit; address 1 after a
     * Q3MetalRenderer_GetPBRMaterial name-fallback miss. */
    uint64_t pbrContentHash;
    const void *pbrMaterial;  /* opaque pointer to q3_pbr_material_t; address 1 = cached miss */
    /* Positive staged-asset validation, keyed by the selected material.
     * Missing files remain retryable while a Documents seed is arriving. */
    const void *pbrUsableMaterial;
} metalTexture_t;

refimport_t ri;

static void MetalTelemetryPrintf(const char *type, int printLevel, const char *format, ...) {
    char message[2048];
    size_t len;
    va_list args;

    if (format == NULL) {
        return;
    }

    va_start(args, format);
    Q_vsnprintf(message, sizeof(message), format, args);
    va_end(args);

    if (ri.Printf != NULL) {
        ri.Printf(printLevel, "%s", message);
    }

    len = strlen(message);
    while (len > 0 && (message[len - 1] == '\n' || message[len - 1] == '\r')) {
        message[--len] = '\0';
    }

    /* Also surface to os_log + sandbox file so host-side tools see us. */
    if (message[0] != '\0') {
        if (type != NULL && type[0] != '\0') {
            os_log(OS_LOG_DEFAULT, "[Q3][%{public}s] %{public}s", type, message);
            Q3_FileLogf("[Q3][%s] %s", type, message);
        } else {
            os_log(OS_LOG_DEFAULT, "[Q3] %{public}s", message);
            Q3_FileLogf("[Q3] %s", message);
        }
    }

    if (type != NULL && type[0] != '\0' && message[0] != '\0') {
        Q3DebugTelemetry_Log(type, message);
    }
}

static void Q3PBRLogf(const char *format, ...) {
    char message[2048];
    va_list args;
    if (format == NULL) return;
    va_start(args, format);
    Q_vsnprintf(message, sizeof(message), format, args);
    va_end(args);
    MetalTelemetryPrintf("metal_pbr_ibl", PRINT_ALL, "%s", message);
}

/* Swift-callable bridge so the Swift PBR loader can write to q3_diag.log via
 * the same channel-tagged pipeline as the C-side hits. Without this, NSLog
 * messages from MetalView.pbrAlbedoTexture(for:) go to Apple System Log only,
 * and host-side debugging needs a Mac attached to Console.app. */
void Q3MetalRenderer_SwiftPBRLog(const char *type, const char *message) {
    if (type == NULL || type[0] == '\0' || message == NULL || message[0] == '\0') {
        return;
    }
    MetalTelemetryPrintf(type, PRINT_ALL, "%s\n", message);
}

static glconfig_t s_glConfig;
static Q3MetalFrameSnapshot s_frameSnapshot;
static Q3MetalSceneView s_sceneView;
static Q3MetalVertex s_vertices[Q3_METAL_MAX_VERTICES];
static Q3MetalDrawCmd s_draws[Q3_METAL_MAX_DRAWS];
static uint32_t s_vertexCount;
static uint32_t s_drawCount;
static uint32_t s_sceneLogCounter;
static float s_currentColor[4] = { 1.0f, 1.0f, 1.0f, 1.0f };
static metalTexture_t s_textures[Q3_METAL_MAX_TEXTURES];
static qhandle_t s_nextTextureHandle = 1;
static qhandle_t s_whiteTextureHandle;
static qhandle_t s_transparentBrandingTextureHandle;
static qhandle_t s_skyTextureHandle;
static qhandle_t s_timHellBaseTextureHandle;
static qhandle_t s_timHellAddTextureHandle;
static qhandle_t *s_worldLightmapHandles;
static int s_worldLightmapCount;

static qboolean MetalRenderAuditEnabled(void) {
    return ri.Cvar_VariableIntegerValue("metal_render_audit") != 0;
}

/* Per-map fog LUT (cycle F1 of fog rendering). LUMP_FOGS in the BSP
 * holds one dfog_t per fog volume; each one names a shader whose
 * fogparms directive we parsed earlier into
 * metalShaderMap_t.hasFog/fogColor/fogDistance. We resolve the name
 * once at world-load time and cache the result so per-frame drawing
 * can index by surface->fogNum without another shader-map walk.
 * hasColor==qfalse means the referenced shader either wasn't parsed
 * or didn't declare fogparms — treat as "no fog" for that volume. */
#define METAL_MAX_WORLD_FOGS 256  /* matches MAX_MAP_FOGS in qfiles.h */
typedef struct {
    char  shaderName[MAX_QPATH];
    qboolean hasColor;
    float color[3];
    float distance;
    float tcScale;
    qboolean hasSurface;
    float surface[4];
    qboolean hasBounds;
    vec3_t bounds[2];
} metalWorldFog_t;
static metalWorldFog_t s_worldFogs[METAL_MAX_WORLD_FOGS];
/* Parallel array exposed to Swift via Q3MetalRenderer_GetWorldFogs.
 * Same count as s_worldFogs; each entry's color[3]+distance matches
 * s_worldFogs[i].color/distance. Entries whose hasColor==qfalse are
 * zeroed out here so Swift seeing distance==0 reliably means "no
 * fog for this volume" even if the fogIndex was passed through. */
static Q3MetalWorldFog s_worldFogsPublic[METAL_MAX_WORLD_FOGS];
static int s_worldFogCount;

/* Flare points harvested from the BSP's MST_FLARE lump. Populated at world
 * load, consumed each frame by the Swift renderer to emit camera-facing
 * additive billboards. Texture handle is set to the resolved 'flareShader'
 * (gfx/misc/flare.tga) during world load — 0 means no flare texture
 * available, flares skip rendering. */
static Q3MetalFlare s_worldFlares[Q3_METAL_MAX_FLARES];
static int s_worldFlareCount;
static uint32_t s_flareTextureHandle;

typedef struct {
    vec3_t mins;
    vec3_t maxs;
    int firstSurface;
    int numSurfaces;
} metalInlineModel_t;

typedef struct {
    qboolean inUse;
    qhandle_t handle;
    char name[MAX_QPATH];
    md3Header_t *md3;
    int inlineModelIndex; /* >0 for BSP inline brush models: "*1", "*2", ... */
} metalModel_t;

typedef struct {
    refEntity_t entity;
    qboolean mirrored;
    uint32_t flags;
} metalSceneEntity_t;

typedef struct {
    uint32_t firstDraw;
    uint32_t drawCount;
} Q3MetalSurfaceDrawRange;

typedef struct {
    uint32_t drawIndex;
    uint32_t stageIndex;
    uint32_t batchIndex;
} Q3MetalWorldBatchEntry;

typedef struct {
    qboolean loaded;
    uint32_t generation;
    uint32_t vertexCount;
    uint32_t indexCount;
    uint32_t drawCount;
    Q3MetalWorldVertex *vertices;
    uint32_t *indices;
    Q3MetalWorldDrawCmd *draws;
    Q3MetalWorldDrawCmd *visibleDraws;
    Q3MetalWorldDrawCmd *probeDraws;
    uint32_t *probeDrawStamps;
    Q3MetalWorldBatchCmd *batches;
    uint32_t batchCount;
    uint32_t batchCapacity;
    uint32_t *batchIndices;
    uint32_t batchIndexCount;
    uint32_t batchIndexCapacity;
    Q3MetalWorldBatchEntry *batchEntries;
    uint32_t batchEntryCount;
    uint32_t batchEntryCapacity;
    uint32_t *batchWriteCursors;
    uint32_t batchWriteCursorCapacity;
    uint32_t visibleDrawCount;
    uint32_t visibleDrawCapacity;
    qboolean visibleDrawsValid;
    uint32_t probeDrawCount;
    uint32_t probeDrawCapacity;
    uint32_t probeDrawStamp;
    Q3MetalSurfaceDrawRange *surfaceDrawRanges;
    int surfaceDrawRangeCount;
    int lastViewCluster;
    uint32_t lastAreaMaskHash;
    qboolean lastAreaMaskValid;
    uint32_t visibleVisCount;      /* PVS/node stamp; only changes when cluster changes. */
    uint32_t visibleSurfaceStamp;  /* Per-frame surface dedupe stamp. */
    /* Parallel table of animated shader slot per draw index.
     * Slot == -1 means static; >= 0 indexes s_shaderMap for per-frame
     * retargeting (fire/lava/teleport on world geometry). */
    int *animShaderSlots;
    uint32_t animatedDrawCount; /* number of draws with slot >= 0 */
    /* BSP lightgrid. LUMP_LIGHTGRID is an array of 8-byte cells
     * (ambient[3] + directed[3] + latLong[2]) sampled at a regular grid
     * over the map volume. Used by SetupEntityLighting to compute
     * per-entity ambient+directed+lightDir so MD3 entities pick up
     * the local room lighting instead of rendering full-white. */
    const byte *lightGrid;
    vec3_t lightGridOrigin;
    vec3_t lightGridSize;     /* cell dims — default (64,64,128) */
    int    lightGridBounds[3]; /* cell counts per axis */
    metalInlineModel_t *inlineModels;
    int inlineModelCount;
    char name[MAX_QPATH];
} metalWorld_t;

static metalWorld_t s_world;
static uint32_t s_animatedMaterialGeneration = 0;

uint32_t Q3MetalRenderer_GetAnimatedMaterialGeneration(void) {
    return __atomic_load_n(&s_animatedMaterialGeneration, __ATOMIC_ACQUIRE);
}
static metalModel_t s_models[Q3_METAL_MAX_MODELS];
static qhandle_t s_nextModelHandle = 1;
static metalSceneEntity_t s_sceneEntities[Q3_METAL_MAX_REFENTITIES];
static uint32_t s_sceneEntityCount;
static Q3MetalLight s_sceneLights[Q3_METAL_MAX_LIGHTS];
static uint32_t s_sceneLightCount;

/* Per-frame scene pool. Captured in RE_RenderScene, consumed by Swift's
 * draw(). sceneCount is reset at frame start in RE_BeginFrame; each
 * RenderScene call appends one entry. Entity + light ranges index into
 * the shared per-frame pools populated alongside. */
static Q3MetalSceneSnapshot s_sceneSnapshots[Q3_METAL_MAX_SCENES];
static uint32_t s_sceneSnapshotCount;

/* Per-frame light pool. s_sceneLights[] is the intake buffer that
 * AddLightToScene fills between ClearScene+RenderScene for the CURRENT
 * scene. At RenderScene time we memcpy those lights to s_frameLights
 * so each scene gets a stable range for Swift to bind by scene. */
static Q3MetalLight s_frameLights[Q3_METAL_MAX_LIGHTS * Q3_METAL_MAX_SCENES];
static uint32_t s_frameLightCount;

/* Scene polys — shadow blobs, bullet marks, blood splats, particle
 * sprays. Submitted by cgame via RE_AddPolyToScene as world-space
 * triangle fans (typically 3-4 verts). We copy into a pool and emit
 * as entity draws at RenderScene time alongside sprites + bolts. */
#define Q3_METAL_MAX_SCENE_POLYS 256
#define Q3_METAL_MAX_SCENE_POLY_VERTS 4096

typedef struct {
    qhandle_t shader;
    int firstVert;
    int numVerts;
    uint32_t fogIndex;
} metalScenePoly_t;

static metalScenePoly_t s_scenePolys[Q3_METAL_MAX_SCENE_POLYS];
static polyVert_t s_scenePolyVerts[Q3_METAL_MAX_SCENE_POLY_VERTS];
static int s_scenePolyCount;
static int s_scenePolyVertCount;

/* Keep every portal entity, including remote camera/roll metadata. The last
 * submitted entity is not necessarily the surface the player is looking at. */
#define METAL_MAX_PORTAL_SURFACES 32
static refEntity_t s_scenePortalSurfaces[METAL_MAX_PORTAL_SURFACES];
static refEntity_t s_framePortalSurfaces[METAL_MAX_PORTAL_SURFACES];
static int s_scenePortalSurfaceCount, s_framePortalSurfaceCount;

/* Audit: once-per-session dedup log for missing-feature tracking. Copies
 * the message string into owned storage so callers can safely pass stack
 * buffers. Only used for genuinely missing renderer features — do NOT
 * add hooks for features we implement; stale warnings create false work.
 * Kept intentionally small (256 slots × 128 chars) to bound memory. */
#define METAL_AUDIT_MAX 256
static char s_auditSeen[METAL_AUDIT_MAX][128];
static int s_auditCount = 0;

static void AuditOnce(const char *msg) {
    int i;
    for (i = 0; i < s_auditCount; ++i) {
        if (strcmp(s_auditSeen[i], msg) == 0) return;
    }
    if (s_auditCount < METAL_AUDIT_MAX) {
        Q_strncpyz(s_auditSeen[s_auditCount], msg, sizeof(s_auditSeen[0]));
        s_auditCount += 1;
    }
    ri.Printf(PRINT_WARNING, "[Q3-AUDIT] %s\n", msg);
}
static Q3MetalEntityVertex *s_entityVertices;
static uint32_t *s_entityIndices;
static Q3MetalEntityDrawCmd *s_entityDraws;
static uint32_t s_entityVertexCount;
static uint32_t s_entityIndexCount;
static uint32_t s_entityDrawCount;
static uint32_t s_entityVertexCapacity;
static uint32_t s_entityIndexCapacity;
static uint32_t s_entityDrawCapacity;
static uint32_t s_entityAcceptedThisFrame;
static uint32_t s_entityAcceptedThirdPersonThisFrame;
static uint32_t s_entityRejectedNullThisFrame;
static uint32_t s_entityRejectedTypeThisFrame;
static uint32_t s_entityRejectedModelThisFrame;

#define METAL_SCENE_ENTITY_FLAG_THIRD_PERSON (1u << 0)
#define METAL_ENTITY_DRAWFLAG_THIRD_PERSON   (1u << 11)

#define MAX_SHADER_MAP_ENTRIES 4096
#define METAL_ANIMMAP_MAX_FRAMES 16
#define Q3_MAX_STAGES 8
#define METAL_STAGE_AUDIT_MAX 1024
#define METAL_DRAW_PLAN_AUDIT_MAX 2048
#define METAL_ENTITY_STAGE_AUDIT_MAX 1024
#define Q3_GL_ZERO 0x0000u
#define Q3_GL_ONE 0x0001u
#define Q3_GL_SRC_COLOR 0x0300u
#define Q3_GL_ONE_MINUS_SRC_COLOR 0x0301u
#define Q3_GL_SRC_ALPHA 0x0302u
#define Q3_GL_ONE_MINUS_SRC_ALPHA 0x0303u
#define Q3_GL_DST_ALPHA 0x0304u
#define Q3_GL_ONE_MINUS_DST_ALPHA 0x0305u
#define Q3_GL_DST_COLOR 0x0306u
#define Q3_GL_ONE_MINUS_DST_COLOR 0x0307u
/* Q3_MAX_TCMODS and Q3TcMod live in metal_renderer_shared.h so both the
 * stub and Swift bindings share the exact same tcMod chain layout. */

typedef struct {
    char mapPath[MAX_QPATH];
    int blendMode;
    uint32_t rawSrcBlend;
    uint32_t rawDstBlend;
    uint32_t depthFunc;
    int rgbGen;
    int rgbGenExplicit;
    int alphaGen;
    int alphaFunc;
    int tcGen;
    /* tcGen vector basis: two world-space vectors. Only consulted when
     * tcGen == 2 (vector). Parsed from `tcGen vector ( x y z ) ( x y z )`.
     * Stored padded as float[4] (xyz + 0) for Swift bridge stability —
     * mirrors Q3MetalWorldStage.tcGenVec0/1 layout. */
    float tcGenVec0[4];
    float tcGenVec1[4];
    /* deformVertexes wave: parsed at shader level, stamped onto every
     * stage on shader close. func=0 means no deform. */
    int deformWaveFunc;
    float deformWaveDiv;
    float deformWaveBase;
    float deformWaveAmp;
    float deformWavePhase;
    float deformWaveFreq;
    int deformMoveFunc;
    float deformMoveVector[3];
    float deformMoveBase;
    float deformMoveAmp;
    float deformMovePhase;
    float deformMoveFreq;
    /* deformVertexes bulge <bulgeWidth> <bulgeHeight> <bulgeSpeed>.
     * Mirrors ioq3 RB_DeformTessGeometry DEFORM_BULGE case in
     * tr_shade_calc.c. Math (per ioq3):
     *   phase  = st.s * bulgeWidth + time * bulgeSpeed
     *   scale  = sin(phase) * bulgeHeight
     *   pos   += normal * scale
     * Used by q3dm4's organic ceiling tube/vein decorations
     * (gothic_block / wallhead family). bulgeWidth = 0 means no
     * bulge (MSL skips the block). */
    float deformBulgeWidth;
    float deformBulgeHeight;
    float deformBulgeSpeed;
    /* deformVertexes autosprite (1) / autoSprite2 (2). Tag-only for
     * the moment — pipeline awareness lands here so a follow-up
     * commit can wire the camera-aligned transform without touching
     * the parser surface. */
    int autospriteMode;
    Q3TcMod tcMods[Q3_MAX_TCMODS];
    int tcModCount;
    int rgbWaveFunc;
    float rgbWaveBase;
    float rgbWaveAmp;
    float rgbWavePhase;
    float rgbWaveFreq;
    int alphaWaveFunc;
    float alphaWaveBase;
    float alphaWaveAmp;
    float alphaWavePhase;
    float alphaWaveFreq;
    /* rgbGen const: fixed RGB tint in [0,1]. Only meaningful when
     * rgbGen == 4 (CGEN_CONST equivalent). Populated from the
     * `rgbGen const ( r g b )` directive. */
    float rgbConstColor[3];
    /* alphaGen const <v>: fixed alpha in [0,1]. Default 1.0. Only
     * meaningful when alphaGen == 4. */
    float alphaConst;
    int useLightmap;
    /* Stamped at shader-map register time from the shader-level
     * METAL_SHADER_CULL_* value. Q3 'cull' is shader-wide so every
     * stage copies from the same source, but propagating it here
     * makes AddWorldDrawStage's single pointer carry all the data
     * Swift needs to pick a pipeline cull state. */
    int cullMode;
    /* Explicit `depthwrite` keyword on the stage, OR opaque (no
     * blendFunc / blendFunc 0). ioq3 sets depthMaskBits=0 for any
     * blendFunc'd stage UNLESS this bit is set. Without it, blended
     * water/grate floors that author `depthwrite` to occlude correctly
     * (e.g. blocks17gwater) leak the chamber below through the surface. */
    int depthWrite;
    int animFrameCount;
    float animFps;
    char animFrames[METAL_ANIMMAP_MAX_FRAMES][MAX_QPATH];
    qhandle_t animTextures[METAL_ANIMMAP_MAX_FRAMES];
    /* Q3 shader script wrap directive: 0 = repeat (default / `map`),
     * 1 = clamp to edge (`clampmap`). Propagated to Q3MetalWorldStage
     * so the Swift draw loop binds the matching MTLSamplerState. */
    int wrapClampMode;
    float pbrRoughness;
    float pbrMetallic;
    /* Eligibility metadata only: the legacy tcMod encoding drops the wave
     * token. Do not admit a non-sin mod replacement to the sin-only RT path. */
    int unsupportedRTStretchWave;
} Q3MetalStage;

enum {
    METAL_SHADER_CULL_DISABLE = 0,
    METAL_SHADER_CULL_BACK = 1,
    METAL_SHADER_CULL_FRONT = 2
};

typedef struct {
    char shaderName[128];
    char mapPath[MAX_QPATH];
    /* tcGenEnv is a shader-level flag kept for a STEP 5 follow-up that
     * will move it onto individual stages. Do not read it for new code;
     * prefer stages[i].tcGen. */
    qboolean tcGenEnv;
    int animFrameCount;
    float animFps;
    char animFrames[METAL_ANIMMAP_MAX_FRAMES][MAX_QPATH];
    qhandle_t animTextures[METAL_ANIMMAP_MAX_FRAMES];
    char skyBoxBase[MAX_QPATH];
    qhandle_t skyFaceTextures[6];
    int cullMode;
    qboolean isPortal;
    qboolean polygonOffset;
    /* Fog volume parameters, extracted from 'fogparms ( r g b ) distance'.
     * hasFog=qtrue means this shader marks a fog volume; color + distance
     * define how much fog accumulates at the far plane. Not yet consumed
     * by the renderer — stored so per-surface fog assignment + a fog
     * pass can be added later without another parser commit. */
    qboolean hasFog;
    float fogColor[3];
    float fogDistance;
    qboolean hasLightmapStage;
    /* Surface should emit a Q3 flare billboard at its centroid. Set when
     * the shader script carries a 'flareShader <tex>' directive. The
     * texture name is ignored — we use the canonical gfx/misc/flare
     * globally, matching how Q3 ships flares visually. */
    qboolean hasFlare;
    /* skyparms enables sky rendering independently of the shader path.
     * surfaceparm sky alone is a BSP/compiler flag, not a render mode. */
    qboolean isSky;
    /* `surfaceparm nodraw` — utility brushes (caulk, hint, clip family,
     * areaportal, clusterportal, donotenter, trigger, origin, skip).
     * Vanilla Q3 silently SKIPS rendering these. Without the skip they
     * appear as translucent grey cones, opaque utility planes covering
     * the sky, and gray "carrier rectangles" co-located with torches. */
    qboolean isNoDraw;
    Q3MetalStage stages[Q3_MAX_STAGES];
    int stageCount;
    q3_pbr_world_mat_t pbrMatClass;
    float pbrRoughness;
    float pbrMetallic;
} metalShaderMap_t;

static metalTexture_t *FindTextureByHandle(qhandle_t handle);

static qboolean s_worldMapAuditActive = qfalse;
static char s_stageAuditSeen[METAL_STAGE_AUDIT_MAX][MAX_QPATH];
static int s_stageAuditSeenCount = 0;
static char s_drawPlanAuditSeen[METAL_DRAW_PLAN_AUDIT_MAX][MAX_QPATH];
static int s_drawPlanAuditSeenCount = 0;
static char s_entityStageAuditSeen[METAL_ENTITY_STAGE_AUDIT_MAX][MAX_QPATH];
static int s_entityStageAuditSeenCount = 0;
static int s_surfaceProbeEmitted = 0;

static void ResetMetalWorldAudits(void) {
    s_worldMapAuditActive = qfalse;
    s_stageAuditSeenCount = 0;
    s_drawPlanAuditSeenCount = 0;
    s_entityStageAuditSeenCount = 0;
    s_surfaceProbeEmitted = 0;
    Com_Memset(s_stageAuditSeen, 0, sizeof(s_stageAuditSeen));
    Com_Memset(s_drawPlanAuditSeen, 0, sizeof(s_drawPlanAuditSeen));
    Com_Memset(s_entityStageAuditSeen, 0, sizeof(s_entityStageAuditSeen));
}

static qboolean AuditSeen(char seen[][MAX_QPATH], int *count, int maxCount, const char *key) {
    int i;
    if (key == NULL || key[0] == '\0') {
        return qtrue;
    }
    for (i = 0; i < *count; ++i) {
        if (!Q_stricmp(seen[i], key)) {
            return qtrue;
        }
    }
    if (*count < maxCount) {
        Q_strncpyz(seen[*count], key, MAX_QPATH);
        *count += 1;
    }
    return qfalse;
}

static qboolean AuditAlreadySeen(char seen[][MAX_QPATH], int count, const char *key) {
    int i;
    if (key == NULL || key[0] == '\0') {
        return qtrue;
    }
    for (i = 0; i < count; ++i) {
        if (!Q_stricmp(seen[i], key)) {
            return qtrue;
        }
    }
    return qfalse;
}

static const char *MetalCullName(int cullMode) {
    switch (cullMode) {
        case METAL_SHADER_CULL_DISABLE: return "none";
        case METAL_SHADER_CULL_FRONT: return "front";
        case METAL_SHADER_CULL_BACK:
        default: return "back";
    }
}

static const char *MetalRgbGenName(int rgbGen) {
    switch (rgbGen) {
        case 1: return "vertex";
        case 2: return "lightingDiffuse";
        case 3: return "wave";
        case 4: return "const";
        case 7: return "identityLighting";
        case 0:
        default: return "identity";
    }
}

static const char *MetalTcGenName(int tcGen) {
    switch (tcGen) {
        case 1: return "environment";
        case 2: return "vector";
        case 0:
        default: return "base";
    }
}

static const char *MetalSrcBlendName(int blendMode) {
    switch (blendMode) {
        case 1: return "GL_SRC_ALPHA";
        case 2: return "GL_SRC_ALPHA";
        case 3: return "GL_DST_COLOR";
        case 4: return "GL_ZERO";
        case 5: return "GL_ONE";
        case 0:
        default: return "GL_ONE";
    }
}

static const char *MetalDstBlendName(int blendMode) {
    switch (blendMode) {
        case 1: return "GL_ONE";
        case 2: return "GL_ONE_MINUS_SRC_ALPHA";
        case 3: return "GL_ZERO";
        case 4: return "GL_ONE_MINUS_SRC_COLOR";
        case 5: return "GL_ONE";
        case 0:
        default: return "GL_ZERO";
    }
}

static const char *MetalRawBlendName(uint32_t factor) {
    switch (factor) {
        case Q3_GL_ZERO: return "GL_ZERO";
        case Q3_GL_ONE: return "GL_ONE";
        case Q3_GL_SRC_COLOR: return "GL_SRC_COLOR";
        case Q3_GL_ONE_MINUS_SRC_COLOR: return "GL_ONE_MINUS_SRC_COLOR";
        case Q3_GL_SRC_ALPHA: return "GL_SRC_ALPHA";
        case Q3_GL_ONE_MINUS_SRC_ALPHA: return "GL_ONE_MINUS_SRC_ALPHA";
        case Q3_GL_DST_ALPHA: return "GL_DST_ALPHA";
        case Q3_GL_ONE_MINUS_DST_ALPHA: return "GL_ONE_MINUS_DST_ALPHA";
        case Q3_GL_DST_COLOR: return "GL_DST_COLOR";
        case Q3_GL_ONE_MINUS_DST_COLOR: return "GL_ONE_MINUS_DST_COLOR";
        default: return "GL_ONE";
    }
}

static int MetalPassForBlendMode(int blendMode) {
    if (blendMode == 5) return 4;
    if (blendMode == 1) return 3;
    if (blendMode == 2) return 2;
    if (blendMode == 3) return 1;
    return 0;
}

static void RawBlendFromMode(int blendMode, uint32_t *src, uint32_t *dst) {
    uint32_t s = Q3_GL_ONE;
    uint32_t d = Q3_GL_ZERO;
    switch (blendMode) {
        case 1: s = Q3_GL_SRC_ALPHA; d = Q3_GL_ONE; break;
        case 2: s = Q3_GL_SRC_ALPHA; d = Q3_GL_ONE_MINUS_SRC_ALPHA; break;
        case 3: s = Q3_GL_DST_COLOR; d = Q3_GL_ZERO; break;
        case 4: s = Q3_GL_ZERO; d = Q3_GL_ONE_MINUS_SRC_COLOR; break;
        case 5: s = Q3_GL_ONE; d = Q3_GL_ONE; break;
        default: break;
    }
    if (src != NULL) *src = s;
    if (dst != NULL) *dst = d;
}

static qboolean MetalStageBlendIsOpaqueForFog(const Q3MetalStage *stage) {
    uint32_t src;
    uint32_t dst;
    if (stage == NULL) {
        return qtrue;
    }
    src = stage->rawSrcBlend;
    dst = stage->rawDstBlend;
    if (src == Q3_GL_ONE && dst == Q3_GL_ZERO) {
        return qtrue;
    }
    /* ioq3 still treats lightmap/filter stages as part of an opaque
     * surface.  Do not classify GL_DST_COLOR/GL_ZERO or
     * GL_ZERO/GL_SRC_COLOR as translucent just because they are blended. */
    if ((src == Q3_GL_DST_COLOR && dst == Q3_GL_ZERO) ||
        (src == Q3_GL_ZERO && dst == Q3_GL_SRC_COLOR)) {
        return qtrue;
    }
    return qfalse;
}

static qboolean MetalShaderShouldEmitFogPass(const metalShaderMap_t *entry,
                                             int emittedStages) {
    if (emittedStages <= 0) {
        return qfalse;
    }
    if (entry == NULL || entry->stageCount <= 0) {
        return qtrue;
    }
    if (entry->hasFog) {
        return qtrue;
    }
    // Opaque base plus additive/alpha overlays still needs one fog pass after
    // all layers, matching Quake's FinishShader behavior.
    if (!MetalStageBlendIsOpaqueForFog(&entry->stages[0])) {
        return qfalse;
    }
    return qtrue;
}

static qboolean MetalVerboseAuditEnabled(void) {
    const char *v = getenv("Q3_VERBOSE_AUDIT");
    return (v != NULL && v[0] == '1');
}

static void MetalAuditShaderName(const char *name, char *out, size_t outSize) {
    char *dot;
    if (out == NULL || outSize == 0) {
        return;
    }
    if (name == NULL) {
        out[0] = '\0';
        return;
    }
    Q_strncpyz(out, name, outSize);
    dot = strrchr(out, '.');
    if (dot == NULL) {
        return;
    }
    if (!Q_stricmp(dot, ".tga") ||
        !Q_stricmp(dot, ".jpg") ||
        !Q_stricmp(dot, ".jpeg") ||
        !Q_stricmp(dot, ".png") ||
        !Q_stricmp(dot, ".pcx")) {
        *dot = '\0';
    }
}

static void EmitMetalStageAudit(const char *shaderName, const metalShaderMap_t *entry) {
    int s;
    if (!s_worldMapAuditActive || shaderName == NULL || entry == NULL || entry->stageCount <= 0) {
        return;
    }
    if (AuditSeen(s_stageAuditSeen, &s_stageAuditSeenCount,
                  METAL_STAGE_AUDIT_MAX, shaderName)) {
        return;
    }
    for (s = 0; s < entry->stageCount; ++s) {
        const Q3MetalStage *st = &entry->stages[s];
        MetalTelemetryPrintf("metal_stage_audit", PRINT_ALL,
            "[metal-stage-audit] shader=%s stage=%d img=%s lm=%d srcBlend=%s dstBlend=%s rgbGen=%s alphaFunc=%d tcGen=%s tcMods=%d depthW=%d cull=%s\n",
            shaderName,
            s,
            st->mapPath[0] ? st->mapPath : "(none)",
            st->useLightmap ? 1 : 0,
            MetalRawBlendName(st->rawSrcBlend),
            MetalRawBlendName(st->rawDstBlend),
            MetalRgbGenName(st->rgbGen),
            st->alphaFunc,
            MetalTcGenName(st->tcGen),
            st->tcModCount,
            st->depthWrite,
            MetalCullName(entry->cullMode));
    }
}

static void EmitMetalDrawPlan(const char *shaderName,
                              int stageIndex,
                              const Q3MetalWorldDrawCmd *draw,
                              const Q3MetalStage *stage,
                              qhandle_t textureHandle,
                              qboolean implicitLightmapBase) {
    char key[MAX_QPATH];
    const metalTexture_t *tex;
    int passIndex;
    qboolean depthWrite;
    if (!s_worldMapAuditActive || shaderName == NULL || draw == NULL || stage == NULL) {
        return;
    }
    passIndex = MetalPassForBlendMode(stage->blendMode);
    depthWrite = (stage->blendMode == 0 || stage->depthWrite != 0) ? qtrue : qfalse;
    Com_sprintf(key, sizeof(key), "%s|%d|%d|%d|%u",
                shaderName, stageIndex, passIndex,
                implicitLightmapBase ? 1 : 0,
                (unsigned)textureHandle);
    if (AuditSeen(s_drawPlanAuditSeen, &s_drawPlanAuditSeenCount,
                  METAL_DRAW_PLAN_AUDIT_MAX, key)) {
        return;
    }
    tex = FindTextureByHandle(textureHandle);
    MetalTelemetryPrintf("metal_draw_plan", PRINT_ALL,
        "[metal-draw-plan] shader=%s stage=%d pass=%d implicitLightmapBase=%d depthTest=1 depthWrite=%d texture=%s fog=%d cull=%s\n",
        shaderName,
        stageIndex,
        passIndex,
        implicitLightmapBase ? 1 : 0,
        depthWrite ? 1 : 0,
        tex ? tex->name : "(none)",
        draw->fogIndex == Q3_METAL_NO_FOG ? -1 : (int)draw->fogIndex,
        MetalCullName(stage->cullMode));
}

static int MetalSurfaceProbeEnabled(void) {
    if (ri.Cvar_Get == NULL) {
        return 0;
    }
    return ri.Cvar_Get("r_surface_probe", "0", 0)->integer != 0;
}

static int MetalSurfaceProbeLimit(void) {
    int limit = 16;
    if (ri.Cvar_Get != NULL) {
        cvar_t *cv = ri.Cvar_Get("r_surface_probe_limit", "16", 0);
        if (cv != NULL) {
            limit = cv->integer;
        }
    }
    if (limit < 1) limit = 1;
    if (limit > 128) limit = 128;
    return limit;
}

static int MetalSurfaceProbeDrawFilter(void) {
    if (ri.Cvar_Get == NULL) {
        return -1;
    }
    return ri.Cvar_Get("r_surface_probe_draw", "-1", 0)->integer;
}

static void MetalSurfaceProbeShaderFilter(char *out, int outSize) {
    if (out == NULL || outSize <= 0) {
        return;
    }
    out[0] = '\0';
    if (ri.Cvar_VariableStringBuffer != NULL) {
        ri.Cvar_VariableStringBuffer("r_surface_probe_shader", out, outSize);
    } else if (ri.Cvar_Get != NULL) {
        const cvar_t *cv = ri.Cvar_Get("r_surface_probe_shader", "", 0);
        if (cv != NULL && cv->string != NULL) {
            Q_strncpyz(out, cv->string, outSize);
        }
    }
}

static qboolean MetalSurfaceProbeShaderMatches(const char *shaderName, const char *filter) {
    char shaderLower[MAX_QPATH];
    char filterLower[MAX_QPATH];
    int i;
    if (filter == NULL || filter[0] == '\0') {
        return qtrue;
    }
    if (shaderName == NULL || shaderName[0] == '\0') {
        return qfalse;
    }
    Q_strncpyz(shaderLower, shaderName, sizeof(shaderLower));
    Q_strncpyz(filterLower, filter, sizeof(filterLower));
    for (i = 0; shaderLower[i] != '\0'; ++i) {
        if (shaderLower[i] >= 'A' && shaderLower[i] <= 'Z') shaderLower[i] += 'a' - 'A';
    }
    for (i = 0; filterLower[i] != '\0'; ++i) {
        if (filterLower[i] >= 'A' && filterLower[i] <= 'Z') filterLower[i] += 'a' - 'A';
    }
    return strstr(shaderLower, filterLower) != NULL ? qtrue : qfalse;
}

static const char *MetalProbePath(const char *path) {
    return (path != NULL && path[0] != '\0') ? path : "-";
}

static const char *MetalAlphaFuncName(uint32_t alphaFunc) {
    switch (alphaFunc) {
        case 1: return "GT0";
        case 2: return "GE128";
        case 3: return "LT128";
        case 0:
        default: return "none";
    }
}

static void MetalTcModsToString(const Q3MetalWorldStage *stage, char *out, size_t outSize) {
    int i;
    size_t used = 0;
    if (out == NULL || outSize == 0) {
        return;
    }
    out[0] = '\0';
    if (stage == NULL || stage->tcModCount == 0) {
        Q_strncpyz(out, "[]", (int)outSize);
        return;
    }
    used += (size_t)Com_sprintf(out + used, (int)(outSize - used), "[");
    for (i = 0; i < (int)stage->tcModCount && i < Q3_MAX_TCMODS && used < outSize; ++i) {
        const Q3TcMod *tc = &stage->tcMods[i];
        used += (size_t)Com_sprintf(out + used, (int)(outSize - used),
                                    "%s{%u %.4g %.4g %.4g %.4g}",
                                    (i == 0) ? "" : ",",
                                    (unsigned)tc->type,
                                    tc->params[0], tc->params[1],
                                    tc->params[2], tc->params[3]);
    }
    if (used + 2 < outSize) {
        Com_sprintf(out + used, (int)(outSize - used), "]");
    } else {
        out[outSize - 1] = '\0';
    }
}

static float MetalSurfaceProbeParallaxScale(void) {
    cvar_t *cv;
    if (ri.Cvar_Get == NULL) {
        return 0.02f;
    }
    cv = ri.Cvar_Get("r_pbr_parallax_scale", "0.02", CVAR_ARCHIVE);
    return cv ? cv->value : 0.02f;
}

static void EmitQ3SurfaceProbe(const char *mapName,
                               int surfaceIndex,
                               const char *shaderName,
                               uint32_t firstDraw,
                               uint32_t endDraw,
                               uint32_t worldFlags,
                               qhandle_t lightmapHandle,
                               qboolean hasLightmap,
                               uint32_t fogIndex) {
    char shaderFilter[MAX_QPATH];
    const metalTexture_t *lightmapTex;
    int drawFilter;
    int limit;
    uint32_t drawIndex;
    uint32_t drawCount;

    if (!MetalSurfaceProbeEnabled()) {
        return;
    }
    drawCount = (endDraw > firstDraw) ? (endDraw - firstDraw) : 0;
    if (drawCount == 0) {
        return;
    }
    MetalSurfaceProbeShaderFilter(shaderFilter, sizeof(shaderFilter));
    drawFilter = MetalSurfaceProbeDrawFilter();
    if (!MetalSurfaceProbeShaderMatches(shaderName, shaderFilter)) {
        return;
    }
    if (drawFilter >= 0 && ((uint32_t)drawFilter < firstDraw || (uint32_t)drawFilter >= endDraw)) {
        return;
    }
    limit = MetalSurfaceProbeLimit();
    if (s_surfaceProbeEmitted >= limit && drawFilter < 0) {
        return;
    }

    lightmapTex = FindTextureByHandle(lightmapHandle);
    MetalTelemetryPrintf("q3_surface_probe", PRINT_ALL,
        "[Q3-SURFACE-PROBE] map='%s' surfaceIndex=%d shaderName='%s' drawRange=%u..%u drawCount=%u worldFlags=0x%08x lightmap=%u/'%s' hasLightmap=%d fog=%d filterShader='%s' filterDraw=%d limit=%d\n",
        mapName ? mapName : "-",
        surfaceIndex,
        shaderName ? shaderName : "-",
        (unsigned)firstDraw,
        (unsigned)endDraw,
        (unsigned)drawCount,
        (unsigned)worldFlags,
        (unsigned)lightmapHandle,
        lightmapTex ? lightmapTex->name : "-",
        hasLightmap ? 1 : 0,
        fogIndex == Q3_METAL_NO_FOG ? -1 : (int)fogIndex,
        shaderFilter,
        drawFilter,
        limit);

    for (drawIndex = firstDraw; drawIndex < endDraw; ++drawIndex) {
        const Q3MetalWorldDrawCmd *draw;
        uint32_t stageIndex;
        if (drawFilter >= 0 && drawIndex != (uint32_t)drawFilter) {
            continue;
        }
        if (drawIndex >= s_world.drawCount && drawIndex >= endDraw) {
            continue;
        }
        draw = &s_world.draws[drawIndex];
        for (stageIndex = 0; stageIndex < draw->stageCount && stageIndex < Q3_METAL_MAX_STAGES; ++stageIndex) {
            const Q3MetalWorldStage *stage = &draw->stages[stageIndex];
            const metalTexture_t *tex = FindTextureByHandle((qhandle_t)stage->textureHandle);
            const metalTexture_t *matTex = NULL;
            const q3_pbr_material_t *mat = NULL;
            const char *materialSource = "none";
            uint32_t materialHandle = stage->pbrMaterialHandle ? stage->pbrMaterialHandle : stage->textureHandle;
            char tcMods[256];
            float parallaxScale = MetalSurfaceProbeParallaxScale();

            matTex = FindTextureByHandle((qhandle_t)materialHandle);
            if (matTex != NULL) {
                mat = (const q3_pbr_material_t *)matTex->pbrMaterial;
                if (Q3PBRMaterialIsMissSentinel(mat)) {
                    mat = NULL;
                    materialSource = "cached-miss";
                } else if (mat != NULL) {
                    materialSource = "hash";
                } else if (matTex->name[0] != '\0') {
                    mat = q3_pbr_lookup_by_name(matTex->name);
                    if (mat != NULL) {
                        materialSource = "name-fallback";
                    }
                }
            }
            MetalTcModsToString(stage, tcMods, sizeof(tcMods));
            MetalTelemetryPrintf("q3_stage_dump", PRINT_ALL,
                "[Q3-STAGE-DUMP] map='%s' surfaceIndex=%d drawIndex=%u stage=%u stageCount=%u shader='%s' texture=%u/'%s' materialHandle=%u materialName='%s' materialHash=%016llx materialSource=%s albedo='%s' normal='%s' roughness='%s' metallic='%s' emissive='%s' height='%s' heightScale=%.4g parallaxEnabled=%d parallaxScale=%.4g parallaxBias=0 atlas=%dx%d@%.3g blendMode=%u srcBlend=%s dstBlend=%s tcGen=%s tcMods=%s rgbGen=%s alphaGen=%u alphaFunc=%s cull=%s depthWrite=%u useLightmap=%u flags=0x%08x firstIndex=%u indexCount=%u\n",
                mapName ? mapName : "-",
                surfaceIndex,
                (unsigned)drawIndex,
                (unsigned)stageIndex,
                (unsigned)draw->stageCount,
                shaderName ? shaderName : "-",
                (unsigned)stage->textureHandle,
                tex ? tex->name : "-",
                (unsigned)materialHandle,
                matTex ? matTex->name : "-",
                (unsigned long long)(matTex ? matTex->pbrContentHash : 0ull),
                materialSource,
                mat ? MetalProbePath(mat->albedo) : "-",
                mat ? MetalProbePath(mat->normal) : "-",
                mat ? MetalProbePath(mat->roughness) : "-",
                mat ? MetalProbePath(mat->metallic) : "-",
                mat ? MetalProbePath(mat->emissive) : "-",
                mat ? MetalProbePath(mat->height) : "-",
                (mat && mat->height) ? parallaxScale : 0.0f,
                (mat && mat->height && parallaxScale > 0.0f) ? 1 : 0,
                parallaxScale,
                mat ? mat->sprite_cols : 0,
                mat ? mat->sprite_rows : 0,
                mat ? mat->sprite_fps : 0.0f,
                (unsigned)stage->blendMode,
                MetalRawBlendName(stage->srcBlend),
                MetalRawBlendName(stage->dstBlend),
                MetalTcGenName((int)stage->tcGen),
                tcMods,
                MetalRgbGenName((int)stage->rgbGen),
                (unsigned)stage->alphaGen,
                MetalAlphaFuncName(stage->alphaFunc),
                MetalCullName((int)stage->cullMode),
                (unsigned)stage->depthWrite,
                (unsigned)stage->useLightmap,
                (unsigned)draw->flags,
                (unsigned)draw->firstIndex,
                (unsigned)draw->indexCount);
        }
    }
    s_surfaceProbeEmitted += 1;
}

static void CopyColor(float *dst, const float *src) {
    dst[0] = src[0];
    dst[1] = src[1];
    dst[2] = src[2];
    dst[3] = src[3];
}

static metalTexture_t *FindTextureByHandle(qhandle_t handle) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_TEXTURES; ++i) {
        if (s_textures[i].inUse && s_textures[i].handle == handle) {
            return &s_textures[i];
        }
    }
    return NULL;
}

static metalTexture_t *FindTextureByName(const char *name) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_TEXTURES; ++i) {
        if (s_textures[i].inUse && !Q_stricmp(s_textures[i].name, name)) {
            return &s_textures[i];
        }
    }
    return NULL;
}

static metalTexture_t *AllocTextureSlot(void) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_TEXTURES; ++i) {
        if (!s_textures[i].inUse) {
            Com_Memset(&s_textures[i], 0, sizeof(s_textures[i]));
            s_textures[i].inUse = qtrue;
            s_textures[i].handle = s_nextTextureHandle++;
            s_textures[i].generation = 1;
            return &s_textures[i];
        }
    }
    return NULL;
}

static metalModel_t *FindModelByHandle(qhandle_t handle) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_MODELS; ++i) {
        if (s_models[i].inUse && s_models[i].handle == handle) {
            return &s_models[i];
        }
    }
    return NULL;
}

static metalModel_t *FindModelByName(const char *name) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_MODELS; ++i) {
        if (s_models[i].inUse && !Q_stricmp(s_models[i].name, name)) {
            return &s_models[i];
        }
    }
    return NULL;
}

static metalModel_t *AllocModelSlot(void) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_MODELS; ++i) {
        if (!s_models[i].inUse) {
            Com_Memset(&s_models[i], 0, sizeof(s_models[i]));
            s_models[i].inUse = qtrue;
            s_models[i].handle = 0x10000000 + s_nextModelHandle++;
            return &s_models[i];
        }
    }
    return NULL;
}

static qboolean MetalPathMatchesImageBase(const char *name, const char *base) {
    size_t len;
    char next;
    if (name == NULL || base == NULL || name[0] == '\0' || base[0] == '\0') {
        return qfalse;
    }
    len = strlen(base);
    if (Q_stricmpn(name, base, (int)len)) {
        return qfalse;
    }
    next = name[len];
    return (next == '\0' || next == '.') ? qtrue : qfalse;
}

static qboolean IsBrandingTextureName(const char *name) {
    return MetalPathMatchesImageBase(name, "textures/nvidia/geforce_banner") ||
           MetalPathMatchesImageBase(name, "textures/nvidia/logo1alpha") ||
           MetalPathMatchesImageBase(name, "textures/nvidia/logo1small") ||
           MetalPathMatchesImageBase(name, "textures/nvidia/logo_alpha") ||
           MetalPathMatchesImageBase(name, "textures/nvidia/nvidia_screen");
}

static qboolean IsBrandingWorldShaderName(const char *name) {
    /* Keep geometry suppression in lockstep with the texture suppression
     * list. Leaving a branded shader's surface alive after RegisterTexture
     * substitutes its 1x1 transparent image still permits later lightmap or
     * additive stages to draw the otherwise invisible carrier geometry. */
    return IsBrandingTextureName(name);
}

static qhandle_t EnsureWhiteTexture(void) {
    metalTexture_t *texture;
    byte *rgba;

    if (s_whiteTextureHandle != 0) {
        return s_whiteTextureHandle;
    }

    texture = AllocTextureSlot();
    if (texture == NULL) {
        return 0;
    }

    rgba = ri.Malloc(4);
    rgba[0] = 255;
    rgba[1] = 255;
    rgba[2] = 255;
    rgba[3] = 255;

    texture->isWhite = qtrue;
    texture->width = 1;
    texture->height = 1;
    texture->rgbaBytes = rgba;
    Q_strncpyz(texture->name, "*white", sizeof(texture->name));
    s_whiteTextureHandle = texture->handle;
    return s_whiteTextureHandle;
}

static qhandle_t EnsureTransparentBrandingTexture(void) {
    metalTexture_t *texture;
    byte *rgba;

    if (s_transparentBrandingTextureHandle != 0) {
        return s_transparentBrandingTextureHandle;
    }

    texture = AllocTextureSlot();
    if (texture == NULL) {
        return EnsureWhiteTexture();
    }

    rgba = ri.Malloc(4);
    rgba[0] = 0;
    rgba[1] = 0;
    rgba[2] = 0;
    rgba[3] = 0;

    texture->width = 1;
    texture->height = 1;
    texture->rgbaBytes = rgba;
    texture->blendMode = 2; /* source-over alpha; harmless for UI fallbacks. */
    Q_strncpyz(texture->name, "*transparent_branding", sizeof(texture->name));
    s_transparentBrandingTextureHandle = texture->handle;
    return s_transparentBrandingTextureHandle;
}

static qhandle_t RegisterRawTexture(const char *name, byte *rgba, int width, int height) {
    metalTexture_t *texture;

    if (rgba == NULL || width <= 0 || height <= 0) {
        return EnsureWhiteTexture();
    }

    texture = FindTextureByName(name);
    if (texture == NULL) {
        texture = AllocTextureSlot();
        if (texture == NULL) {
            ri.Free(rgba);
            return EnsureWhiteTexture();
        }
        Q_strncpyz(texture->name, name, sizeof(texture->name));
    } else if (texture->rgbaBytes != NULL) {
        ri.Free(texture->rgbaBytes);
        texture->rgbaBytes = NULL;
        texture->generation += 1;
    }

    texture->width = width;
    texture->height = height;
    texture->rgbaBytes = rgba;
    texture->isLightmap = (!Q_stricmpn(name, "*lightmap", 9)) ? qtrue : qfalse;
    return texture->handle;
}

static qhandle_t EnsureSkyTexture(void) {
    metalTexture_t *texture;
    byte *rgba;

    if (s_skyTextureHandle != 0) {
        return s_skyTextureHandle;
    }

    texture = AllocTextureSlot();
    if (texture == NULL) {
        return EnsureWhiteTexture();
    }

    rgba = ri.Malloc(4);
    rgba[0] = 18;
    rgba[1] = 14;
    rgba[2] = 26;
    rgba[3] = 255;

    texture->width = 1;
    texture->height = 1;
    texture->rgbaBytes = rgba;
    Q_strncpyz(texture->name, "*sky_fallback", sizeof(texture->name));
    s_skyTextureHandle = texture->handle;
    return s_skyTextureHandle;
}

/* Sky-face texture lookup helper; defined past the metalShaderMap_t
 * struct. Takes the sky shader name and a normal direction, returns
 * the handle of the matching face texture, or 0 if the shader has no
 * skyparms directive (caller falls back to legacy sky). */
static qhandle_t GetSkyFaceTextureForSurface(const char *shaderName,
                                             float nx, float ny, float nz);

/* Forward declaration — the shader-map lookup lives further down the
 * file. IsSkyShaderName is called during BSP load, well after
 * LoadAllShaders has populated the map, so the lookup always resolves. */
static const metalShaderMap_t *ShaderMap_LookupEntry(const char *name);

static qboolean IsSkyShaderName(const char *name) {
    const metalShaderMap_t *entry;
    qboolean isSky;

    if (name == NULL || name[0] == '\0') {
        return qfalse;
    }

    /* Parsed directives take precedence over directory names. For example,
     * textures/skies/xblacksky_dm7 is an opaque black surface, not a sky:
     * routing it through the sky pass loses its depth and surface fog. */
    entry = ShaderMap_LookupEntry(name);
    if (entry != NULL) {
        isSky = entry->isSky;
    } else {
        isSky = (!Q_stricmpn(name, "textures/skies/", 15) ||
                 !Q_stricmpn(name, "env/", 4)) ? qtrue : qfalse;
    }

    /* q3dm17 uses textures/skies/blacksky which is marked isSky=0 in the
     * shader map (intentional opaque black surface for raster). In pure RT
     * mode this produces a featureless black sky. Force sky treatment so RT
     * renders a proper sky gradient instead of an opaque black surface. */
    if (!Q_stricmp(name, "textures/skies/blacksky")) {
        return qtrue;
    }

    return isSky;
}

static qboolean IsTimHellShaderName(const char *name) {
    (void)name;
    /* Legacy local-geometry tim_hell special-case is disabled.
     * It renders sky shader stages directly on BSP polys, which causes
     * obvious rectangular artifacts around q3dm1's teleporter area.
     * Sky shaders should flow through the generic sky path until full
     * multi-stage sky rendering is implemented. */
    return qfalse;
}

static qboolean IsDrawableWorldShader(const dshader_t *shader) {
    int surfaceFlags;

    if (shader == NULL) {
        return qfalse;
    }

    surfaceFlags = LittleLong(shader->surfaceFlags);
    if (surfaceFlags & SURF_NODRAW) {
        return qfalse;
    }
    if (IsBrandingWorldShaderName(shader->shader)) {
        static char s_brandWorldSeen[8][MAX_QPATH];
        static int s_brandWorldSeenCount = 0;
        qboolean seen = qfalse;
        int i;
        for (i = 0; i < s_brandWorldSeenCount; ++i) {
            if (!Q_stricmp(s_brandWorldSeen[i], shader->shader)) { seen = qtrue; break; }
        }
        if (!seen) {
            if (s_brandWorldSeenCount < (int)(sizeof(s_brandWorldSeen) / sizeof(s_brandWorldSeen[0]))) {
                Q_strncpyz(s_brandWorldSeen[s_brandWorldSeenCount++], shader->shader, MAX_QPATH);
            }
            MetalTelemetryPrintf("metal_branding", PRINT_ALL,
                "[Q3-BRANDING] skipped world shader '%s'\n", shader->shader);
        }
        return qfalse;
    }

    return qtrue;
}

static void SetupWorldDraw(Q3MetalWorldDrawCmd *draw,
                           uint32_t firstIndex,
                           uint32_t indexCount,
                           qhandle_t lightmapTextureHandle,
                           uint32_t flags,
                           uint32_t fogIndex) {
    draw->firstIndex = firstIndex;
    draw->indexCount = indexCount;
    draw->lightmapTextureHandle = (uint32_t)lightmapTextureHandle;
    draw->flags = flags;
    draw->stageCount = 0;
    draw->fogIndex = fogIndex;
}

static void AddWorldDrawStage(Q3MetalWorldDrawCmd *draw,
                              qhandle_t textureHandle,
                              const Q3MetalStage *src) {
    Q3MetalWorldStage *stage;
    int i;
    int count;
    if (draw == NULL || src == NULL || draw->stageCount >= Q3_METAL_MAX_STAGES) {
        return;
    }
    stage = &draw->stages[draw->stageCount++];
    stage->textureHandle = (uint32_t)textureHandle;
    stage->blendMode = (uint32_t)src->blendMode;
    stage->srcBlend = src->rawSrcBlend;
    stage->dstBlend = src->rawDstBlend;
    stage->depthFunc = src->depthFunc;
    stage->tcGen = (uint32_t)src->tcGen;
    /* tcGen vector basis (only meaningful when tcGen == 2). Always copy
     * regardless of mode so stale values don't leak into a later
     * vector-mode stage if the destination slot is reused. */
    for (int k = 0; k < 4; ++k) {
        stage->tcGenVec0[k] = src->tcGenVec0[k];
        stage->tcGenVec1[k] = src->tcGenVec1[k];
    }
    /* deformVertexes wave (shader-level, stamped onto every stage by
     * the parser on shader close). func=0 means no deform. */
    stage->deformWaveFunc  = (uint32_t)src->deformWaveFunc;
    stage->deformWaveDiv   = src->deformWaveDiv;
    stage->deformWaveBase  = src->deformWaveBase;
    stage->deformWaveAmp   = src->deformWaveAmp;
    stage->deformWavePhase = src->deformWavePhase;
    stage->deformWaveFreq  = src->deformWaveFreq;
    stage->deformMoveFunc  = (uint32_t)src->deformMoveFunc;
    stage->deformMoveVector[0] = src->deformMoveVector[0];
    stage->deformMoveVector[1] = src->deformMoveVector[1];
    stage->deformMoveVector[2] = src->deformMoveVector[2];
    stage->deformMoveBase  = src->deformMoveBase;
    stage->deformMoveAmp   = src->deformMoveAmp;
    stage->deformMovePhase = src->deformMovePhase;
    stage->deformMoveFreq  = src->deformMoveFreq;
    /* deformVertexes bulge — q3dm4 organic tube/vein decorations.
     * See Q3MetalWorldStage struct comment in shared.h for math. */
    stage->deformBulgeWidth  = src->deformBulgeWidth;
    stage->deformBulgeHeight = src->deformBulgeHeight;
    stage->deformBulgeSpeed  = src->deformBulgeSpeed;
    /* deformVertexes autosprite/autoSprite2 mode. Tag-only — propagated
     * to a draw flag below so Swift can route to a future autosprite
     * vertex shader path. The actual camera-aligned billboard transform
     * is a follow-up commit. */
    stage->autospriteMode  = (uint32_t)src->autospriteMode;
    /* OR the matching draw-cmd flag bit so Swift / future audits can
     * see which draws are autosprite-shaded without walking stages.
     * Only stage 0's mode counts — Q3 deformVertexes is shader-wide. */
    if (draw->stageCount == 1) {
        if (src->autospriteMode == 1) {
            draw->flags |= Q3_METAL_WORLD_DRAWFLAG_AUTOSPRITE;
        } else if (src->autospriteMode == 2) {
            draw->flags |= Q3_METAL_WORLD_DRAWFLAG_AUTOSPRITE2;
        }
    }
    /* One-shot audit so we can grep '[autosprite-audit]' to see which
     * shaders actually exercise this path on a given map. Bounded to
     * 16 unique handles. */
    if (src->autospriteMode != 0 && MetalVerboseAuditEnabled()) {
        static uint32_t s_autoSeen[16];
        static int s_autoCount = 0;
        int dup = 0;
        for (int j = 0; j < s_autoCount; ++j) {
            if (s_autoSeen[j] == (uint32_t)textureHandle) { dup = 1; break; }
        }
        if (!dup && s_autoCount < 16) {
            const metalTexture_t *t = FindTextureByHandle(textureHandle);
            s_autoSeen[s_autoCount++] = (uint32_t)textureHandle;
            ri.Printf(PRINT_ALL,
                "[autosprite-audit] handle=%u name='%s' mode=%d (1=autosprite, 2=autoSprite2)\n",
                (unsigned)textureHandle,
                t ? t->name : "(no-tex)",
                (int)src->autospriteMode);
        }
    }
    /* One-shot world tcGen=env audit: print up to 16 unique tcGen-env
     * texture handles so we can correlate chrome/reflective surfaces in
     * captures. Fires only when tcGen==1 (environment). */
    if (src->tcGen == 1 && MetalVerboseAuditEnabled()) {
        static uint32_t s_envHandlesSeen[16];
        static int s_envHandlesCount = 0;
        int found = 0;
        for (int j = 0; j < s_envHandlesCount; ++j) {
            if (s_envHandlesSeen[j] == (uint32_t)textureHandle) { found = 1; break; }
        }
        if (!found && s_envHandlesCount < 16) {
            const metalTexture_t *t = FindTextureByHandle(textureHandle);
            s_envHandlesSeen[s_envHandlesCount++] = (uint32_t)textureHandle;
            ri.Printf(PRINT_ALL, "[world-env-audit] handle=%u name='%s' blend=%u\n",
                      (unsigned)textureHandle,
                      t ? t->name : "(no-tex)",
                      (unsigned)src->blendMode);
        }
    }
    count = src->tcModCount;
    if (count < 0) count = 0;
    if (count > Q3_MAX_TCMODS) count = Q3_MAX_TCMODS;
    stage->tcModCount = (uint32_t)count;
    for (i = 0; i < count; ++i) {
        stage->tcMods[i] = src->tcMods[i];
    }
    for (; i < Q3_MAX_TCMODS; ++i) {
        stage->tcMods[i].type = 0;
        stage->tcMods[i].params[0] = 0.0f;
        stage->tcMods[i].params[1] = 0.0f;
        stage->tcMods[i].params[2] = 0.0f;
        stage->tcMods[i].params[3] = 0.0f;
    }
    stage->rgbGen = (uint32_t)src->rgbGen;
    stage->alphaGen = (uint32_t)src->alphaGen;
    stage->alphaFunc = (uint32_t)src->alphaFunc;
    /* STEP 6: propagate shader cullMode. Values match
     * METAL_SHADER_CULL_DISABLE=0 / BACK=1 / FRONT=2; Swift consumes
     * this directly when picking setCullMode per draw. */
    stage->cullMode = (uint32_t)src->cullMode;
    stage->useLightmap = (uint32_t)src->useLightmap;
    /* Explicit `depthwrite` keyword OR opaque base stage. ioq3 sets
     * GLS_DEPTHMASK_TRUE for these; we forward the bit so Swift can
     * pick a depth-write-ON state even on a filter/alpha/additive
     * pass. Opaque stages (blendMode==0) implicitly get depth-write
     * via the opaque pipeline anyway, so this bit only matters for
     * blended stages. */
    stage->depthWrite = (uint32_t)src->depthWrite;
    stage->rgbWaveFunc = (uint32_t)src->rgbWaveFunc;
    stage->rgbWaveBase = src->rgbWaveBase;
    stage->rgbWaveAmp = src->rgbWaveAmp;
    stage->rgbWavePhase = src->rgbWavePhase;
    stage->rgbWaveFreq = src->rgbWaveFreq;
    stage->alphaWaveFunc = (uint32_t)src->alphaWaveFunc;
    stage->alphaWaveBase = src->alphaWaveBase;
    stage->alphaWaveAmp = src->alphaWaveAmp;
    stage->alphaWavePhase = src->alphaWavePhase;
    stage->alphaWaveFreq = src->alphaWaveFreq;
    stage->rgbConstColor[0] = (src->rgbGen == 4) ? src->rgbConstColor[0] : 1.0f;
    stage->rgbConstColor[1] = (src->rgbGen == 4) ? src->rgbConstColor[1] : 1.0f;
    stage->rgbConstColor[2] = (src->rgbGen == 4) ? src->rgbConstColor[2] : 1.0f;
    /* Mode 7 uses the existing scalar as portal fade range, not constant alpha. */
    stage->alphaConst = (src->alphaGen == 4 || src->alphaGen == 7) ? src->alphaConst : 1.0f;
    /* Q3 `clampmap` directive — propagated from the parser through
     * Q3MetalStage. Swift draw loop reads stage.wrapClampMode to pick
     * between worldSamplerState (.repeat) and uiSamplerState
     * (.clampToEdge). Replaces the coarse all-entity-clamp hack from
     * MetalView.swift lines 3267/3504/4330 that killed the quad-damage
     * breathing shell on viewmodels. */
    stage->wrapClampMode = (uint32_t)src->wrapClampMode;
    stage->pbrRoughness = (src->pbrRoughness > 0.0f) ? src->pbrRoughness : 0.55f;
    stage->pbrMetallic = (src->pbrRoughness > 0.0f) ? src->pbrMetallic : 0.30f;
    stage->pbrMaterialHandle = (uint32_t)textureHandle;
}

/* Fallback for draws with no parsed .shader entry — construct a minimal
 * opaque stage inline. Used when a texture binds directly via
 * RegisterTexture() without going through the shader-map. */
static void AddWorldDrawStageSimple(Q3MetalWorldDrawCmd *draw,
                                    qhandle_t textureHandle,
                                    int blendMode,
                                    int rgbGen,
                                    int alphaFunc) {
    Q3MetalStage tmp;
    Com_Memset(&tmp, 0, sizeof(tmp));
    tmp.blendMode = blendMode;
    RawBlendFromMode(blendMode, &tmp.rawSrcBlend, &tmp.rawDstBlend);
    tmp.rgbGen = rgbGen;
    tmp.rgbConstColor[0] = 1.0f;
    tmp.rgbConstColor[1] = 1.0f;
    tmp.rgbConstColor[2] = 1.0f;
    tmp.alphaConst = 1.0f;
    tmp.pbrRoughness = 0.55f;
    tmp.pbrMetallic = 0.30f;
    tmp.alphaFunc = alphaFunc;
    tmp.cullMode = METAL_SHADER_CULL_BACK;
    AddWorldDrawStage(draw, textureHandle, &tmp);
}

/* True iff `entry` already has at least one stage with useLightmap=1.
 * Used to decide whether to inject an implicit lightmap-multiply pass
 * for shaders that don't explicitly declare `map $lightmap`. */
static qboolean shaderHasExplicitLightmapStage(const metalShaderMap_t *entry) {
    int i;
    if (entry == NULL) return qfalse;
    for (i = 0; i < entry->stageCount; ++i) {
        if (entry->stages[i].useLightmap) return qtrue;
    }
    return qfalse;
}

/* True iff this is a "normal diffuse world" shader that should receive
 * the implicit lightmap multiply pass. Excludes emissive light fixtures
 * (additive blend), alpha-blended decals, and effect shaders so the
 * implicit pass doesn't crush ceiling lights into darkness. Stock Q3's
 * R_StageIteratorGeneric adds the implicit lightmap on first-stage-
 * opaque shaders only. */
static qboolean shaderShouldInjectImplicitLightmap(const metalShaderMap_t *entry) {
    int i;
    if (entry == NULL || entry->stageCount <= 0) return qtrue; /* unknown shader → default to lit */
    if (shaderHasExplicitLightmapStage(entry)) return qfalse;
    /* Skip when any stage uses a non-opaque blend: additive, alpha-
     * modulated additive, alpha, filter, subtract, full-add. Q3 light
     * fixtures and glow surfaces author themselves like this and are
     * meant to be fullbright. */
    for (i = 0; i < entry->stageCount; ++i) {
        int bm = (int)entry->stages[i].blendMode;
        if (bm != 0) return qfalse; /* 0 = opaque GL_ONE/GL_ZERO */
    }
    return qtrue;
}

static qboolean MetalStageCanCarryCollapsedLightmap(const Q3MetalStage *stage) {
    if (stage == NULL || stage->useLightmap) {
        return qfalse;
    }
    if (stage->blendMode == 0) {
        return qtrue;
    }
    /* Alpha-blended world decals/glass often author a trailing lightmap
     * filter stage only to darken the decal source. With the global pass
     * order running alpha before filter, keeping that as a later pass
     * modulates the whole destination rectangle. Collapse the lightmap
     * into the alpha source instead; additive/filter/subtract FX stay
     * explicit/fullbright. */
    if (stage->blendMode == 2) {
        return qtrue;
    }
    return qfalse;
}

static int MetalShaderCombinedLightmapBaseStage(const metalShaderMap_t *entry,
                                                qboolean hasLightmap,
                                                qhandle_t lightmapHandle) {
    if (!hasLightmap || lightmapHandle == 0) {
        return -1;
    }
    if (entry == NULL || entry->stageCount <= 0) {
        return 0;
    }
    if (entry->hasFog) {
        return -1;
    }
    if (entry->stageCount == 1 && shaderShouldInjectImplicitLightmap(entry)) {
        return 0;
    }
    if (entry->stageCount >= 2 &&
        !entry->stages[0].useLightmap &&
        MetalStageCanCarryCollapsedLightmap(&entry->stages[0]) &&
        entry->stages[1].useLightmap &&
        entry->stages[1].blendMode == 3) {
        return 0;
    }
    if (entry->stageCount >= 2 &&
        entry->stages[0].useLightmap &&
        !entry->stages[1].useLightmap &&
        entry->stages[1].blendMode == 3) {
        return 1;
    }
    return -1;
}

static void AddWorldDrawLightmapBaseStage(Q3MetalWorldDrawCmd *draw,
                                          qhandle_t lightmapHandle,
                                          const metalShaderMap_t *entry,
                                          int blendMode,
                                          int depthWrite) {
    Q3MetalStage tmp;
    Com_Memset(&tmp, 0, sizeof(tmp));
    if (entry != NULL && entry->stageCount > 0) {
        tmp.deformWaveFunc = entry->stages[0].deformWaveFunc;
        tmp.deformWaveDiv = entry->stages[0].deformWaveDiv;
        tmp.deformWaveBase = entry->stages[0].deformWaveBase;
        tmp.deformWaveAmp = entry->stages[0].deformWaveAmp;
        tmp.deformWavePhase = entry->stages[0].deformWavePhase;
        tmp.deformWaveFreq = entry->stages[0].deformWaveFreq;
        tmp.deformMoveFunc = entry->stages[0].deformMoveFunc;
        tmp.deformMoveVector[0] = entry->stages[0].deformMoveVector[0];
        tmp.deformMoveVector[1] = entry->stages[0].deformMoveVector[1];
        tmp.deformMoveVector[2] = entry->stages[0].deformMoveVector[2];
        tmp.deformMoveBase = entry->stages[0].deformMoveBase;
        tmp.deformMoveAmp = entry->stages[0].deformMoveAmp;
        tmp.deformMovePhase = entry->stages[0].deformMovePhase;
        tmp.deformMoveFreq = entry->stages[0].deformMoveFreq;
        tmp.autospriteMode = entry->stages[0].autospriteMode;
    }
    tmp.blendMode = blendMode;
    RawBlendFromMode(blendMode, &tmp.rawSrcBlend, &tmp.rawDstBlend);
    tmp.rgbGen = 0;
    tmp.alphaGen = 0;
    tmp.cullMode = entry != NULL ? entry->cullMode : METAL_SHADER_CULL_BACK;
    tmp.depthWrite = depthWrite;
    tmp.useLightmap = 1;
    AddWorldDrawStage(draw, lightmapHandle, &tmp);
}

/* Forward-decl so SetEntityDrawColor can invoke the helper defined
 * immediately below it. Both functions are static and adjacent — the
 * forward decl keeps the diff tight without reordering large blocks. */
static void CopyTextureTcModsToDrawCmd(uint32_t cursor, qhandle_t textureHandle);

/* Copy refEntity_t.shader.rgba into the per-draw entityColor slot so
 * MSL rgbGen=entity / alphaGen=entity / oneMinusEntity branches can
 * reach it without fishing it back out of the per-vertex color (which
 * has Lambert diffuse already baked in). Mirrors the shader.rgba[3]==0
 * → default-white convention used by the per-vertex color path.
 *
 * textureHandle is the draw cmd's bound texture — used to copy the
 * texture's stage-0 tcMod chain into the per-entity draw cmd so the
 * Swift entity vertex shader can apply scroll/scale/rotate UV
 * transforms. Without this hop the customShader entity draws had no
 * UV animation: quad shell chrome / regen shimmer / battlesuit pulse
 * all rendered static instead of scrolling. Pass 0 if the caller
 * cannot supply a texture handle — the tcMod chain falls back to
 * count=0 (identity transform). */
static double s_entitySceneTimeSeconds = 0;

static void SetEntityDrawColor(uint32_t cursor, const refEntity_t *e, qhandle_t textureHandle) {
    s_entityDraws[cursor].lightmapTextureHandle = 0;
    if (e != NULL && e->shader.rgba[3] != 0) {
        s_entityDraws[cursor].entityColor[0] = (float)e->shader.rgba[0] / 255.0f;
        s_entityDraws[cursor].entityColor[1] = (float)e->shader.rgba[1] / 255.0f;
        s_entityDraws[cursor].entityColor[2] = (float)e->shader.rgba[2] / 255.0f;
        s_entityDraws[cursor].entityColor[3] = (float)e->shader.rgba[3] / 255.0f;
    } else {
        s_entityDraws[cursor].entityColor[0] = 1.0f;
        s_entityDraws[cursor].entityColor[1] = 1.0f;
        s_entityDraws[cursor].entityColor[2] = 1.0f;
        s_entityDraws[cursor].entityColor[3] = 1.0f;
    }
    /* shaderTime must be scene seconds minus entity's own offset, not
     * cls.realtime (which is wall-clock). Use the per-scene time set in
     * RE_RenderScene so all entities share a consistent clock. */
    s_entityDraws[cursor].shaderTime = Q3MetalRenderer_DiagnosticShaderTime(
        (float)(s_entitySceneTimeSeconds - (e != NULL ? e->shaderTime.f : 0.0f)));
    /* tcMod chain copy via the helper below. Order doesn't matter since
     * tcMod fields are independent of entityColor / shaderTime. */
    CopyTextureTcModsToDrawCmd(cursor, textureHandle);
}

/* Copy a texture's stage-0 tcMod chain into the per-entity draw cmd so
 * the Swift entity vertex shader can apply scroll/scale/rotate/stretch
 * UV transforms. Without this hop, customShader entity draws had no UV
 * animation — quad shell chrome stayed static, regen/battlesuit shimmers
 * didn't animate. Mirrors the per-stage tcMod plumbing already present
 * on Q3MetalWorldStage for the world pipeline. Called adjacent to
 * SetEntityDrawColor at every entity emit site. Safe to call on draws
 * whose texture has no tcMods (count stays 0, shader applies identity). */
static void CopyTextureTcModsToDrawCmd(uint32_t cursor, qhandle_t textureHandle) {
    const metalTexture_t *tex = FindTextureByHandle(textureHandle);
    int n, i;
    if (tex == NULL) {
        s_entityDraws[cursor].tcModCount = 0;
        return;
    }
    n = (int)tex->tcModCount;
    if (n < 0) n = 0;
    if (n > Q3_MAX_TCMODS) n = Q3_MAX_TCMODS;
    s_entityDraws[cursor].tcModCount = (uint32_t)n;
    for (i = 0; i < n; ++i) {
        s_entityDraws[cursor].tcMods[i] = tex->tcMods[i];
    }
}

/* Heuristic: should alpha be synthesized when a JPG fallback is loaded
 * for this texture? Stock Q3's FX sprites (plasma bolts, explosions,
 * blood splats, flares) ship as .tga with alpha; when the .tga is
 * missing we fall through to a .jpg that has no alpha channel. Without
 * alpha the full billboard quad draws opaque, producing hard-edged
 * orbs/rectangles instead of just the bright center. Synthesize alpha
 * from luminance for paths known to be FX-only. */
/* True when the basename suggests an FX overlay (glow, flare, glass,
 * explosion, etc.) rather than a solid model skin. Used to gate the
 * luminance-alpha synth on models/weapons2/, models/ammo/,
 * models/powerups/ — those dirs hold BOTH solid base skins (rocketl.tga,
 * plasma.tga) and FX overlays (rocketl_flare.tga, plasma_glo.tga, f_*.tga).
 * Applying the radial soft-mask to a solid skin tears the model apart at
 * UV regions near texture corners, so restrict to known FX name patterns. */
static qboolean PathHasFXNameMarker(const char *path) {
    const char *base = path;
    const char *p;
    if (path == NULL) return qfalse;
    for (p = path; *p; ++p) {
        if (*p == '/' || *p == '\\') base = p + 1;
    }
    if (Q_stristr(base, "_glo")   != NULL) return qtrue;  /* _glo / _glow */
    if (Q_stristr(base, "_fx")    != NULL) return qtrue;
    if (Q_stristr(base, "fx_")    != NULL) return qtrue;
    if (Q_stristr(base, "_flare") != NULL) return qtrue;
    if (Q_stristr(base, "_flame") != NULL) return qtrue;
    if (Q_stristr(base, "_glass") != NULL) return qtrue;
    if (Q_stristr(base, "_trail") != NULL) return qtrue;
    if (Q_stristr(base, "_e.")    != NULL) return qtrue;  /* emissive companion */
    if (Q_stristr(base, "explos") != NULL) return qtrue;
    if (Q_stristr(base, "smoke")  != NULL) return qtrue;
    if (Q_stristr(base, "puff")   != NULL) return qtrue;
    if (Q_stristr(base, "spark")  != NULL) return qtrue;
    if (Q_stristr(base, "beam")   != NULL) return qtrue;
    if (Q_stristr(base, "bullet") != NULL) return qtrue;
    if (Q_stristr(base, "blood")  != NULL) return qtrue;
    if (Q_stristr(base, "muzzle") != NULL) return qtrue;
    if (Q_stristr(base, "tracer") != NULL) return qtrue;
    if ((base[0] == 'f' || base[0] == 'F') && base[1] == '_') return qtrue; /* f_* = flash */
    return qfalse;
}

static qboolean WeaponModelPathHasExplicitFXMarker(const char *path) {
    const char *base = path;
    const char *p;
    char stem[MAX_QPATH];
    if (path == NULL) return qfalse;
    if (Q_stricmpn(path, "models/weapons2/", 16)) return qfalse;
    for (p = path; *p; ++p) {
        if (*p == '/' || *p == '\\') base = p + 1;
    }
    if (base[0] == '\0') return qfalse;
    COM_StripExtension(base, stem, sizeof(stem));

    if ((stem[0] == 'f' || stem[0] == 'F') && stem[1] == '_') return qtrue; /* f_* = muzzle flash */
    if (Q_stristr(stem, ".glow")  != NULL) return qtrue;
    if (Q_stristr(stem, "_glo")   != NULL) return qtrue;
    if (Q_stristr(stem, "glow")   != NULL) return qtrue;
    if (Q_stristr(stem, "flare")  != NULL) return qtrue;
    if (Q_stristr(stem, "flash")  != NULL) return qtrue;
    if (Q_stristr(stem, "muzzle") != NULL) return qtrue;
    if (Q_stristr(stem, "laser")  != NULL) return qtrue;
    if (Q_stristr(stem, "beam")   != NULL) return qtrue;
    if (Q_stristr(stem, "bolt")   != NULL) return qtrue;
    if (Q_stristr(stem, "spark")  != NULL) return qtrue;
    if (Q_stristr(stem, "smoke")  != NULL) return qtrue;
    if (Q_stristr(stem, "puff")   != NULL) return qtrue;
    if (Q_stristr(stem, "explos") != NULL) return qtrue;
    if (Q_stristr(stem, "tracer") != NULL) return qtrue;
    return qfalse;
}

static qboolean TextureNeedsLuminanceAlpha(const char *path) {
    /* Synthesize alpha for textures whose .tga was authored with a
     * DARK (near-black) background + bright emissive core. Max(R,G,B)
     * cleanly recovers the alpha mask: black/dark borders become
     * alpha=0, bright cores keep alpha~255. Required because:
     *
     *   1. When .tga is missing and we fall back to .jpg, there is no
     *      alpha channel — RGB gets padded with alpha=255 everywhere,
     *      producing hard-edged opaque quads under alpha-blend shaders
     *      (the classic "yellow rectangle around the explosion").
     *   2. Additive shaders don't technically need alpha, but the dark
     *      borders still contribute non-zero color through JPEG
     *      compression artifacts. Synthesizing alpha from luminance
     *      doubles as a safe per-pixel RGB mask: we zero out RGB
     *      alongside alpha when alpha would be ~0.
     *
     * Allow-list these FX prefixes (Q3 texture convention: FX/UI/HUD
     * all use dark-bg TGAs). The pattern intentionally excludes
     * world-surface textures like textures/ and env/ where a JPG
     * without alpha is the right outcome. */
    if (path == NULL || path[0] == '\0') return qfalse;
    if (!Q_stricmpn(path, "sprites/", 8)) return qtrue;
    if (!Q_stricmpn(path, "models/weaphits/", 16)) return qtrue;  /* all FX */
    /* For the three model subdirs that mix solid skins and FX overlays,
     * synth only when the basename matches an FX name pattern. Avoids
     * radial-mask wrecking solid plasma/rail/shotgun/ammo skins when the
     * .tga is missing and we fall back to the .jpg base color. */
    if (!Q_stricmpn(path, "models/powerups/", 16)) return PathHasFXNameMarker(path);
    if (!Q_stricmpn(path, "models/ammo/", 12))     return PathHasFXNameMarker(path);
    if (!Q_stricmpn(path, "models/weapons2/", 16)) return WeaponModelPathHasExplicitFXMarker(path);
    // textures/sfx/ and textures/effects/ removed: stock world JPGs have no alpha
    // and radial masking would zero their RGB. Sprite/model heuristics below remain.
    if (!Q_stricmpn(path, "gfx/damage/", 11)) return qtrue;
    if (!Q_stricmpn(path, "gfx/misc/", 9)) return qtrue;
    if (!Q_stricmpn(path, "gfx/2d/", 7)) return qtrue;
    if (!Q_stricmpn(path, "powerups/", 9)) return qtrue;
    if (!Q_stricmpn(path, "menu/art/", 9)) return qtrue;
    /* Menu medals are circular alpha-masked badges authored as TGAs
     * (menu/medals/medal_assist.tga etc., pak4/pak5). If the .tga is
     * absent and we land on a JPG fallback, synthesize alpha so the
     * badge doesn't render as an opaque rectangle. */
    if (!Q_stricmpn(path, "menu/medals/", 12)) return qtrue;
    /* HUD icons (weapon, ammo, health, armor) are alpha-masked sprites
     * with transparent backgrounds. Same JPG-fallback risk. */
    if (!Q_stricmpn(path, "icons/", 6)) return qtrue;
    return qfalse;
}

static void SynthesizeAlphaFromLuminance(byte *rgba, int width, int height) {
    /* Reconstruct an alpha mask for textures whose .tga (with proper
     * alpha) is missing and we fell back to .jpg (which has no alpha
     * channel — R_LoadJPG fills it 255). Without alpha, the entire
     * billboard quad draws opaque (the classic "yellow rectangle
     * around the rocket explosion").
     *
     * Q3 FX textures fall into two patterns and we have to handle both
     * without knowing which one we have:
     *
     *   A. Emissive core on near-black background (plasma bolt sprites,
     *      rail beam, lightning bolt). max(R,G,B) cleanly recovers the
     *      original mask.
     *   B. Uniform bright fireball / smoke puff that *fills* the
     *      texture (rocketExplosion, plasmaExplosion, smokePuff). The
     *      original .tga used a circular alpha mask to fade to corners
     *      — luminance alone produces alpha=255 everywhere → a yellow
     *      square. Apply a radial soft-mask centered on the texture so
     *      corners fade out regardless of source content.
     *
     * Both factors are multiplied together. Pattern A is unaffected
     * (the radial fade is gentle in the central area). Pattern B gets
     * the round shape it needs.
     *
     * Also: clamp very low luminance to alpha=0 + zero RGB so JPG
     * compression noise can't contribute under additive blending. */
    const int count = width * height;
    const int alphaFloor = 24;       /* ~9% of 255; below this → masked */
    const float halfW = width  * 0.5f;
    const float halfH = height * 0.5f;
    const float invHalfW = 1.0f / (halfW > 0.0f ? halfW : 1.0f);
    const float invHalfH = 1.0f / (halfH > 0.0f ? halfH : 1.0f);
    int i;
    for (i = 0; i < count; ++i) {
        int r = rgba[i * 4 + 0];
        int g = rgba[i * 4 + 1];
        int b = rgba[i * 4 + 2];
        int lum = r > g ? r : g;
        if (b > lum) lum = b;

        /* Radial soft mask: 1.0 at center, 0.0 at corners (r2>=1). */
        int x = i % width;
        int y = i / width;
        float dx = ((float)x + 0.5f - halfW) * invHalfW;
        float dy = ((float)y + 0.5f - halfH) * invHalfH;
        float r2 = dx * dx + dy * dy;
        float radial = 1.0f - r2;
        if (radial < 0.0f) radial = 0.0f;
        if (radial > 1.0f) radial = 1.0f;
        /* Smoothstep-ish — softer falloff than linear. */
        radial = radial * radial * (3.0f - 2.0f * radial);

        int a = (int)(lum * radial + 0.5f);
        if (a < alphaFloor) {
            rgba[i * 4 + 0] = 0;
            rgba[i * 4 + 1] = 0;
            rgba[i * 4 + 2] = 0;
            rgba[i * 4 + 3] = 0;
        } else {
            rgba[i * 4 + 3] = (byte)a;
        }
    }
}

/* Try loading <base><ext> for ext in {.tga, .jpg, .jpeg}. Returns true
 * on first success, populates rgba/width/height and resolvedName. */
static qboolean TryLoadExtChain(const char *origName, const char *base,
                                byte **rgba, int *width, int *height,
                                char *resolvedName, size_t resolvedNameSize) {
    static const char *extensions[] = { ".tga", ".jpg", ".jpeg" };
    int i;
    for (i = 0; i < (int)ARRAY_LEN(extensions); ++i) {
        char candidate[MAX_QPATH];
        qboolean isJpg = Q_stricmp(extensions[i], ".tga") != 0;
        Com_sprintf(candidate, sizeof(candidate), "%s%s", base, extensions[i]);
        if (!isJpg) {
            R_LoadTGA(candidate, rgba, width, height);
        } else {
            R_LoadJPG(candidate, rgba, width, height);
        }
        if (*rgba != NULL && *width > 0 && *height > 0) {
            /* JPG has no alpha — R_LoadJPG fills it with 255. For FX
             * paths that expected the .tga's alpha mask, synthesize
             * one from the RGB luminance so the bright core draws and
             * the dark background is masked out. */
            if (isJpg && TextureNeedsLuminanceAlpha(origName)) {
                SynthesizeAlphaFromLuminance(*rgba, *width, *height);
            }
            Q_strncpyz(resolvedName, candidate, resolvedNameSize);
            return qtrue;
        }
    }
    return qfalse;
}

static qboolean TryLoadImageRGBA(const char *name, byte **rgba, int *width, int *height, char *resolvedName, size_t resolvedNameSize) {
    char base[MAX_QPATH];
    const char *ext;

    *rgba = NULL;
    *width = 0;
    *height = 0;

    Q_strncpyz(base, name, sizeof(base));
    ext = COM_GetExtension(base);
    if (ext[0] != '\0') {
        COM_StripExtension(base, base, sizeof(base));
    }

    /* (1) requested-case extension chain. */
    if (TryLoadExtChain(name, base, rgba, width, height, resolvedName, resolvedNameSize)) {
        return qtrue;
    }

    /* (2) Case-folded basename retry. iOS pak files (zip) are
     * case-sensitive but stock Q3 ships levelshots and a handful of
     * other paths with uppercase basenames (`levelshots/Q3DM1.jpg`,
     * etc.) that the UI requests in lowercase. Try uppercasing just
     * the filename portion (preserve directory case so `MENU/ART/`
     * isn't generated). */
    {
        char upperBase[MAX_QPATH];
        Q_strncpyz(upperBase, base, sizeof(upperBase));
        char *fname = strrchr(upperBase, '/');
        fname = fname ? (fname + 1) : upperBase;
        Q_strupr(fname);
        if (Q_stricmp(upperBase, base) != 0) {
            if (TryLoadExtChain(name, upperBase, rgba, width, height, resolvedName, resolvedNameSize)) {
                return qtrue;
            }
        }
    }

    /* (3) `_df` (deferred icon) strip fallback. Stock Q3 has
     * `icons/iconw_machinegun.tga` but cgame's UI code requests
     * the deferred-load variant `icons/iconw_machinegun_df` which
     * was never shipped. Drop the suffix and retry rather than
     * fall through to white. */
    {
        size_t blen = strlen(base);
        if (blen > 3 && !Q_stricmp(base + blen - 3, "_df")) {
            char stripped[MAX_QPATH];
            Q_strncpyz(stripped, base, sizeof(stripped));
            stripped[blen - 3] = '\0';
            if (TryLoadExtChain(name, stripped, rgba, width, height, resolvedName, resolvedNameSize)) {
                return qtrue;
            }
        }
    }

    return qfalse;
}

static const char *ShaderMap_Lookup(const char *name);
static qhandle_t ShaderMap_ResolveCurrentFrame(const char *name);
static int ShaderMap_FindAnimatedSlot(const char *name);
static qhandle_t ShaderMap_AnimatedSlotCurrentHandle(int slot, float shaderTime);
static const metalShaderMap_t *ShaderMap_LookupEntry(const char *name);
static int ShaderMap_GetBlendMode(const char *name);
static int ShaderMap_HasPolygonOffset(const char *name);
static int ShaderMap_GetAlphaFunc(const char *name);
static int ShaderMap_GetTcGenEnv(const char *name);
static int ShaderMap_GetRgbGen(const char *name);
static int ShaderMap_GetRgbGenExplicit(const char *name);
static int ShaderMap_GetAlphaGen(const char *name);
static void ShaderMap_GetRgbWave(const char *name, int *func, float *base, float *amp, float *phase, float *freq);
static void ShaderMap_GetAlphaWave(const char *name, int *func, float *base, float *amp, float *phase, float *freq);
static void ShaderMap_GetRgbConst(const char *name, float outRgb[3]);
static float ShaderMap_GetAlphaConst(const char *name);
static void ShaderMap_GetTcMods(const char *name, int *outCount, Q3TcMod *outMods);
static void ShaderMap_GetDeformWave(const char *name, int *func, float *div, float *base,
                                    float *amp, float *phase, float *freq);
static int s_pendingAnimSlot;
static float s_pendingScrollS;
static float s_pendingScrollT;
static int s_pendingBlendMode;
static int s_pendingAlphaFunc;

static qboolean PBRPathExists(const char *path) {
    struct stat st;
    return path != NULL && path[0] != '\0' && stat(path, &st) == 0 && st.st_size > 0;
}

static qboolean PBRMaterialHasAnyPath(const q3_pbr_material_t *m) {
    return m != NULL &&
           (m->albedo || m->normal || m->roughness ||
            m->metallic || m->emissive || m->height);
}

static qboolean PBRMaterialHasExistingPath(const q3_pbr_material_t *m) {
    return m != NULL &&
           (PBRPathExists(m->albedo) ||
            PBRPathExists(m->normal) ||
            PBRPathExists(m->roughness) ||
            PBRPathExists(m->metallic) ||
            PBRPathExists(m->emissive) ||
            PBRPathExists(m->height));
}

static qboolean PBRMaterialUsableForStagedAssets(const q3_pbr_material_t *m) {
    if (m == NULL) return qfalse;
    if (!PBRMaterialHasAnyPath(m)) return qtrue;
    return PBRMaterialHasExistingPath(m);
}

static qboolean PBRTextureMaterialUsable(metalTexture_t *tex,
                                         const q3_pbr_material_t *m) {
    if (m == NULL) return qfalse;
    if (tex->pbrUsableMaterial == m) return qtrue;
    if (!PBRMaterialUsableForStagedAssets(m)) return qfalse;
    /* Loaded assets, like the corresponding Metal textures, stay valid for
     * this renderer lifetime. Avoid stat() on every sidecar query / animMap
     * refresh. A different selected material must pass validation again. */
    tex->pbrUsableMaterial = m;
    return qtrue;
}

static qhandle_t RegisterTexture(const char *name) {
    metalTexture_t *existing;
    metalTexture_t *texture;
    byte *rgba;
    int width;
    int height;
    char resolvedName[MAX_QPATH];

    if (name == NULL || name[0] == '\0' || !Q_stricmp(name, "white")) {
        return EnsureWhiteTexture();
    }

    /* Some stock/custom shader scripts contain accidental duplicate path
     * separators (pak0 base_wall.shader has textures//base_wall/...).
     * id FS tolerates this, but our direct image loader/key cache did not,
     * causing a white fallback on nv15. Canonicalize before lookup/load. */
    {
        char cleanName[MAX_QPATH];
        int si = 0;
        int di = 0;
        qboolean changed = qfalse;
        char prev = '\0';
        while (name[si] != '\0' && di < (int)sizeof(cleanName) - 1) {
            char c = name[si++];
            if (c == '\\') {
                c = '/';
                changed = qtrue;
            }
            if (c == '/' && prev == '/') {
                changed = qtrue;
                continue;
            }
            cleanName[di++] = c;
            prev = c;
        }
        cleanName[di] = '\0';
        if (changed && cleanName[0] != '\0') {
            return RegisterTexture(cleanName);
        }
    }
    /* Q3 internal sentinel shaders use '$whiteimage' / '*white' /
     * '*whiteimage' / '*default' as their stage map. The engine was
     * expected to return the built-in 1x1 white texture; our filesystem
     * loader otherwise burns cycles trying to find a file that never
     * existed and falls through to the warn + white-cache path. Short-
     * circuit here so direct Q3 calls (RegisterShader("$whiteimage"))
     * and texture lookups routed through here both resolve instantly. */
    if (!Q_stricmp(name, "$whiteimage") ||
        !Q_stricmp(name, "*white") ||
        !Q_stricmp(name, "*whiteimage") ||
        !Q_stricmp(name, "*default")) {
        return EnsureWhiteTexture();
    }
    if (IsBrandingTextureName(name)) {
        static char s_brandTextureSeen[8][MAX_QPATH];
        static int s_brandTextureSeenCount = 0;
        qboolean seen = qfalse;
        int i;
        for (i = 0; i < s_brandTextureSeenCount; ++i) {
            if (!Q_stricmp(s_brandTextureSeen[i], name)) { seen = qtrue; break; }
        }
        if (!seen) {
            if (s_brandTextureSeenCount < (int)(sizeof(s_brandTextureSeen) / sizeof(s_brandTextureSeen[0]))) {
                Q_strncpyz(s_brandTextureSeen[s_brandTextureSeenCount++], name, MAX_QPATH);
            }
            MetalTelemetryPrintf("metal_branding", PRINT_ALL,
                "[Q3-BRANDING] transparent texture '%s'\n", name);
        }
        return EnsureTransparentBrandingTexture();
    }

    {
        static char seen[256][MAX_QPATH];
        static int seenCount = 0;
        int i;
        qboolean alreadySeen = qfalse;
        for (i = 0; i < seenCount; ++i) {
            if (!Q_stricmp(seen[i], name)) { alreadySeen = qtrue; break; }
        }
        if (!alreadySeen && seenCount < 256) {
            Q_strncpyz(seen[seenCount++], name, MAX_QPATH);
            /* Demoted to DEVELOPER — PRINT_ALL drowned out actual
             * diagnostics. Use `\developer 1` from the console to
             * re-enable per-asset request tracing. */
            MetalTelemetryPrintf("metal_asset_request", PRINT_DEVELOPER, "Metal asset request: '%s'\n", name);
        }
    }

    existing = FindTextureByName(name);
    if (existing != NULL) {
        return existing->handle;
    }

    /* Keep a logical animated shader's own handle and metadata. Returning
     * a frame texture here lost the parent name and mutated shared frame
     * metadata; per-entity age could never select the correct stage/frame. */
    if (!TryLoadImageRGBA(name, &rgba, &width, &height, resolvedName, sizeof(resolvedName))) {
        /* Shader-name → texture-path resolver. The .shader scripts map
         * logical names (models/powerups/health/yellow) to actual files
         * (textures/effects/envmapyel.tga). Historically we only tried
         * entry->mapPath; walk the parsed stages + animFrames too so
         * multi-stage + animated shaders also resolve. */
        const metalShaderMap_t *entry = ShaderMap_LookupEntry(name);
        qboolean resolved = qfalse;
        qboolean diag = (!Q_stricmp(name, "textures/sfx/border11c") ||
                         !Q_stricmp(name, "textures/sfx/xmetalfloor_wall_5b") ||
                         !Q_stricmp(name, "textures/gothic_block/killblock_i4b"));
        if (diag) {
            ri.Printf(PRINT_ALL,
                "[TEX-DBG] resolving '%s' entry=%s stageCount=%d entry.mapPath='%s'\n",
                name,
                entry ? "FOUND" : "NULL",
                entry ? entry->stageCount : 0,
                entry ? (entry->mapPath[0] ? entry->mapPath : "(empty)") : "n/a");
        }
        if (entry != NULL) {
            /* If any stage's mapPath is a sentinel ($whiteimage / *white /
             * *whiteimage / *default) the shader's intent is "render a
             * stage of 1x1 white, alpha/rgbGen-driven". Return the built-
             * in white handle directly instead of walking the stages and
             * failing to load from disk. Caches the miss-free path for
             * sprite effects like viewBloodBlend, smokePuff, tracers, etc. */
            int ws;
            qboolean wantsWhite = qfalse;
            const char *mp = entry->mapPath;
            if (mp[0] == '$' || mp[0] == '*') {
                if (!Q_stricmp(mp, "$whiteimage") || !Q_stricmp(mp, "*white") ||
                    !Q_stricmp(mp, "*whiteimage") || !Q_stricmp(mp, "*default")) {
                    wantsWhite = qtrue;
                }
            }
            for (ws = 0; !wantsWhite && ws < entry->stageCount; ++ws) {
                const char *sp = entry->stages[ws].mapPath;
                if (sp[0] != '$' && sp[0] != '*') continue;
                if (!Q_stricmp(sp, "$whiteimage") || !Q_stricmp(sp, "*white") ||
                    !Q_stricmp(sp, "*whiteimage") || !Q_stricmp(sp, "*default")) {
                    wantsWhite = qtrue;
                }
            }
            if (wantsWhite) {
                if (diag) ri.Printf(PRINT_ALL, "[TEX-DBG]   entry uses $whiteimage sentinel → white\n");
                return EnsureWhiteTexture();
            }
            if (entry->animFrameCount > 0 && entry->animFrames[0][0] != '\0') {
                if (TryLoadImageRGBA(entry->animFrames[0], &rgba, &width, &height, resolvedName, sizeof(resolvedName))) {
                    resolved = qtrue;
                    if (diag) ri.Printf(PRINT_ALL, "[TEX-DBG]   via animFrames[0] '%s' → '%s'\n", entry->animFrames[0], resolvedName);
                } else if (diag) {
                    ri.Printf(PRINT_ALL, "[TEX-DBG]   animFrames[0]='%s' load FAILED\n", entry->animFrames[0]);
                }
            }
            if (!resolved && entry->mapPath[0] != '\0') {
                if (TryLoadImageRGBA(entry->mapPath, &rgba, &width, &height, resolvedName, sizeof(resolvedName))) {
                    resolved = qtrue;
                    if (diag) ri.Printf(PRINT_ALL, "[TEX-DBG]   via entry.mapPath '%s' → '%s'\n", entry->mapPath, resolvedName);
                } else if (diag) {
                    ri.Printf(PRINT_ALL, "[TEX-DBG]   entry.mapPath='%s' load FAILED\n", entry->mapPath);
                }
            }
            if (!resolved) {
                int si;
                for (si = 0; si < entry->stageCount && !resolved; ++si) {
                    if (entry->stages[si].useLightmap) {
                        if (diag) ri.Printf(PRINT_ALL, "[TEX-DBG]   stage[%d] skipped (lightmap)\n", si);
                        continue;
                    }
                    if (entry->stages[si].mapPath[0] == '\0') {
                        if (diag) ri.Printf(PRINT_ALL, "[TEX-DBG]   stage[%d] skipped (empty mapPath)\n", si);
                        continue;
                    }
                    if (TryLoadImageRGBA(entry->stages[si].mapPath, &rgba, &width, &height, resolvedName, sizeof(resolvedName))) {
                        resolved = qtrue;
                        if (diag) ri.Printf(PRINT_ALL, "[TEX-DBG]   via stages[%d].mapPath '%s' → '%s'\n", si, entry->stages[si].mapPath, resolvedName);
                    } else if (diag) {
                        ri.Printf(PRINT_ALL, "[TEX-DBG]   stages[%d].mapPath='%s' load FAILED\n", si, entry->stages[si].mapPath);
                    }
                }
            }
        }
        /* Missing player icon (e.g. a bot in bots.txt whose model was
         * never shipped — 'james' is the stock example). Before giving
         * up, try the same file under models/players/sarge/, which is
         * always present. Scoped by path so we don't accidentally route
         * unrelated missing textures to sarge. */
        if (!resolved) {
            const char *sub = strstr(name, "models/players/");
            const char *tail = strstr(name, "/icon_default");
            if (sub != NULL && tail != NULL && tail > sub) {
                char fallback[MAX_QPATH];
                Q_strncpyz(fallback, "models/players/sarge/icon_default.tga", sizeof(fallback));
                if (TryLoadImageRGBA(fallback, &rgba, &width, &height, resolvedName, sizeof(resolvedName))) {
                    resolved = qtrue;
                }
            }
        }
        if (!resolved) {
            /* Remember the miss so subsequent lookups skip the shader-map
             * walk and don't re-spam the warning. Finite cap, dedup by
             * name. The returned handle is the shared white texture.
             * Structured `[asset-miss]` log lets future agents grep by
             * category and see the resolution path that was tried. */
            static char s_missSeen[1024][MAX_QPATH];
            static int s_missSeenCount = 0;
            int mi;
            qboolean alreadyLogged = qfalse;
            for (mi = 0; mi < s_missSeenCount; ++mi) {
                if (!Q_stricmp(s_missSeen[mi], name)) { alreadyLogged = qtrue; break; }
            }
            if (!alreadyLogged) {
                if (s_missSeenCount < (int)(sizeof(s_missSeen) / sizeof(s_missSeen[0]))) {
                    Q_strncpyz(s_missSeen[s_missSeenCount++], name, MAX_QPATH);
                }
                /* Categorize by leading path so the user can quickly
                 * triage which subsystem to investigate. */
                const char *cat = "other";
                if      (!Q_stricmpn(name, "menu/",        5))  cat = "menu";
                else if (!Q_stricmpn(name, "ui/",          3))  cat = "ui";
                else if (!Q_stricmpn(name, "levelshots/", 11)) cat = "levelshot";
                else if (!Q_stricmpn(name, "icons/",       6))  cat = "icon";
                else if (!Q_stricmpn(name, "powerups/",    9))  cat = "powerup";
                else if (!Q_stricmpn(name, "sprites/",     8))  cat = "sprite";
                else if (!Q_stricmpn(name, "gfx/",         4))  cat = "gfx";
                else if (!Q_stricmpn(name, "models/",      7))  cat = "model";
                else if (!Q_stricmpn(name, "textures/",    9))  cat = "world";
                MetalTelemetryPrintf("metal_asset_miss", PRINT_WARNING,
                    "[asset-miss] cat=%s name='%s' shader=%s mapPath='%s' stages=%d\n",
                    cat, name,
                    entry ? "found" : "notfound",
                    (entry && entry->mapPath[0]) ? entry->mapPath : "(empty)",
                    entry ? entry->stageCount : 0);
            }
            return EnsureWhiteTexture();
        }
    }

    texture = AllocTextureSlot();
    if (texture == NULL) {
        ri.Printf(PRINT_WARNING, "Metal stub: texture registry full, dropping '%s'\n", name);
        ri.Free(rgba);
        return EnsureWhiteTexture();
    }

    texture->width = width;
    texture->height = height;
    texture->rgbaBytes = rgba;
    Q_strncpyz(texture->name, name, sizeof(texture->name));

    /* PBR Phase 1: hash the just-loaded BGRA pixels and check the
     * RTX Remix material table. The cost is one XXH3 pass of the
     * mip-0 bytes; q3_pbr_lookup is O(1). Gated by r_pbrMaterials so
     * a default-off ship doesn't pay the hashing cost. Stats:
     * q3_pbr_stats_t->hashes_seen counts everything we hash,
     * hashes_matched counts table hits — surface this for tuning. */
    if (q3_pbr_enabled() && q3_pbr_table_ready() && rgba != NULL) {
        uint64_t h = q3_pbr_hash_rgba(rgba, width, height);
        texture->pbrContentHash = h;
        q3_pbr_stats_inc_hashes_seen();
        const q3_pbr_material_t *m = q3_pbr_lookup(h);
        const q3_pbr_material_t *mn = NULL;
        if (m != NULL && !PBRMaterialUsableForStagedAssets(m)) {
            mn = q3_pbr_lookup_by_name(name);
            if (mn != NULL) {
                m = mn;
            } else {
                MetalTelemetryPrintf("metal_pbr_hit", PRINT_ALL,
                    "[Q3-PBR] hash-match skipped missing-assets name='%s' hash=%016llX\n",
                    name, (unsigned long long)h);
                m = NULL;
            }
        }
        if (m != NULL) {
            texture->pbrMaterial = m;
            q3_pbr_stats_inc_hashes_matched();
            MetalTelemetryPrintf("metal_pbr_hit", PRINT_ALL,
                "[Q3-PBR] %s name='%s' hash=%016llX albedo=%s normal=%s\n",
                mn ? "name-fallback-for-missing-hash-assets" : "hash-match",
                name, (unsigned long long)h,
                m->albedo ? "yes" : "-",
                m->normal ? "yes" : "-");
        } else {
            /* Phase 1 Path A: hash didn't match (RTX Remix hash
             * algorithm is undetermined — see PBR-PHASE-1-HASH-STATUS.md).
             * Fall back to descriptive-name match against the small
             * `materials_by_name` table extracted from mod.usda. Hit
             * rate ~20 materials covering weapon ammo box pickups +
             * FX assets. */
            const q3_pbr_material_t *mn = q3_pbr_lookup_by_name(name);
            if (mn != NULL) {
                texture->pbrMaterial = mn;
                q3_pbr_stats_inc_hashes_matched();
                MetalTelemetryPrintf("metal_pbr_hit", PRINT_ALL,
                    "[Q3-PBR] name-match shader='%s' albedo=%s normal=%s\n",
                    name,
                    mn->albedo ? "yes" : "-",
                    mn->normal ? "yes" : "-");
            }
        }
    }
    /* Propagate blend mode from the shader-map entry that resolved
     * this texture. Used by entity draw to decide additive pipeline. */
    texture->blendMode = ShaderMap_GetBlendMode(name);
    texture->polygonOffset = ShaderMap_HasPolygonOffset(name);
    texture->alphaFunc = ShaderMap_GetAlphaFunc(name);
    texture->tcGenEnv = ShaderMap_GetTcGenEnv(name);
    texture->rgbGen = ShaderMap_GetRgbGen(name);
    texture->rgbGenExplicit = ShaderMap_GetRgbGenExplicit(name);
    texture->alphaGen = ShaderMap_GetAlphaGen(name);
    ShaderMap_GetRgbWave(name, &texture->rgbWaveFunc,
                         &texture->rgbWaveBase, &texture->rgbWaveAmp,
                         &texture->rgbWavePhase, &texture->rgbWaveFreq);
    ShaderMap_GetAlphaWave(name, &texture->alphaWaveFunc,
                           &texture->alphaWaveBase, &texture->alphaWaveAmp,
                           &texture->alphaWavePhase, &texture->alphaWaveFreq);
    ShaderMap_GetRgbConst(name, texture->rgbConstColor);
    texture->alphaConst = ShaderMap_GetAlphaConst(name);
    ShaderMap_GetTcMods(name, &texture->tcModCount, texture->tcMods);
    /* Shader-level deformVertexes wave (entity halo). The shader-map's
     * stage 0 carries the parsed values; without this propagation,
     * customShader textures (powerups/quadWeapon, powerups/quad, regen,
     * battlesuit) leave texture->deformWaveFunc at 0 and the entity
     * vertex shader skips the offset → halo collapses into silhouette. */
    ShaderMap_GetDeformWave(name, &texture->deformWaveFunc,
                            &texture->deformWaveDiv, &texture->deformWaveBase,
                            &texture->deformWaveAmp, &texture->deformWavePhase,
                            &texture->deformWaveFreq);
    if (Q_stricmp(name, resolvedName)) {
        MetalTelemetryPrintf("metal_asset_loaded", PRINT_ALL, "Metal stub: loaded '%s' from '%s' (%dx%d)\n", name, resolvedName, width, height);
    }
    /* Corner-pixel diag for additive FX textures: GL_ONE/GL_ONE adds
     * source RGB as-is, so nonzero RGB in the dark borders of flame/
     * smoke/spark sprites paints a visible "carrier rectangle" on the
     * wall behind. Logs RGB at the 4 corners + center of any *flame*
     * texture so we can tell whether the source is clean (.tga authored
     * with strict black borders) or noisy (.jpg fallback). Gated on the
     * shader-name strstr so the log doesn't flood for non-FX assets. */
    if (rgba != NULL && width > 0 && height > 0 &&
        (strstr(name, "flame") || strstr(name, "Flame"))) {
        const int W = width, H = height;
        const byte *p = rgba;
        #define PX(x, y) (&p[((y) * W + (x)) * 4])
        const byte *tl = PX(0, 0);
        const byte *tr = PX(W - 1, 0);
        const byte *bl = PX(0, H - 1);
        const byte *br = PX(W - 1, H - 1);
        const byte *ct = PX(W / 2, H / 2);
        #undef PX
        const char *ext = strrchr(resolvedName, '.');
        MetalTelemetryPrintf("metal_fx_corner", PRINT_ALL,
            "[Q3-DIAG-FX] '%s' from '%s' (%s) %dx%d corners "
            "TL=(%u,%u,%u,%u) TR=(%u,%u,%u,%u) BL=(%u,%u,%u,%u) "
            "BR=(%u,%u,%u,%u) CT=(%u,%u,%u,%u)\n",
            name, resolvedName, ext ? ext : "?", W, H,
            tl[0], tl[1], tl[2], tl[3],
            tr[0], tr[1], tr[2], tr[3],
            bl[0], bl[1], bl[2], bl[3],
            br[0], br[1], br[2], br[3],
            ct[0], ct[1], ct[2], ct[3]);

        /* Proactive Case-1 clamp: zero out near-black pixels regardless
         * of .tga or .jpg source. GL_ONE/GL_ONE additive blend treats
         * every RGB byte as a direct contribution to the wall behind,
         * so a single border row of (2,2,2) JPG noise on a 256-wide
         * sprite paints a 256-pixel-wide ~6% gray rectangle on the
         * torch sconce. The existing SynthesizeAlphaFromLuminance only
         * fires for .jpg fallbacks via TextureNeedsLuminanceAlpha; this
         * clamp runs unconditionally for flame textures so the carrier
         * disappears whether the source is .jpg (noisy) or .tga (with
         * a stray off-by-one authored border). Threshold of 10 on the
         * R+G+B sum gates anything ~3/255 per channel — well below any
         * actual flame highlight, well above quiet JPEG / TGA noise. */
        const int pixelCount = W * H;
        byte *q = rgba;
        for (int i = 0; i < pixelCount; ++i) {
            if ((int)q[0] + (int)q[1] + (int)q[2] < 10) {
                q[0] = 0; q[1] = 0; q[2] = 0;
            }
            q += 4;
        }
    }
    /* One-shot alpha-channel diag for the q3dm1 floor ring shader
     * (textures/gothic_floor/center2trn.tga). The shader layers two
     * GL_SRC_ALPHA/GL_ONE_MINUS_SRC_ALPHA passes of this TGA on top of
     * a fireswirl base; the ring detail lives entirely in the alpha
     * channel. If the on-device TGA loads with alpha=0 (no real alpha
     * channel preserved, or all-zero authored alpha) the overlay
     * collapses to a passthrough and the ring disappears, leaving the
     * fire visible on a near-black quad — the reported bug. No RGB
     * clamp here: this texture relies on its alpha mask. */
    if (rgba != NULL && width > 0 && height > 0 &&
        strstr(name, "center2trn") != NULL) {
        const int W = width, H = height;
        const byte *p = rgba;
        const byte *tl = &p[(0 * W + 0) * 4];
        const byte *tr = &p[(0 * W + (W - 1)) * 4];
        const byte *bl = &p[((H - 1) * W + 0) * 4];
        const byte *br = &p[((H - 1) * W + (W - 1)) * 4];
        const byte *ct = &p[((H / 2) * W + (W / 2)) * 4];
        const int pixelCount = W * H;
        int aMin = 255, aMax = 0;
        int a0 = 0, a255 = 0;
        for (int i = 0; i < pixelCount; ++i) {
            int a = rgba[i * 4 + 3];
            if (a < aMin) aMin = a;
            if (a > aMax) aMax = a;
            if (a == 0)   ++a0;
            if (a == 255) ++a255;
        }
        const char *ext = strrchr(resolvedName, '.');
        MetalTelemetryPrintf("metal_center2trn_diag", PRINT_ALL,
            "[Q3-DIAG-CENTER2TRN] '%s' from '%s' (%s) %dx%d "
            "alpha min=%d max=%d a0=%d/%d (%.1f%%) a255=%d/%d (%.1f%%) "
            "TL=(%u,%u,%u,%u) TR=(%u,%u,%u,%u) BL=(%u,%u,%u,%u) "
            "BR=(%u,%u,%u,%u) CT=(%u,%u,%u,%u)\n",
            name, resolvedName, ext ? ext : "?", W, H,
            aMin, aMax,
            a0, pixelCount, pixelCount ? (100.0 * a0 / pixelCount) : 0.0,
            a255, pixelCount, pixelCount ? (100.0 * a255 / pixelCount) : 0.0,
            tl[0], tl[1], tl[2], tl[3],
            tr[0], tr[1], tr[2], tr[3],
            bl[0], bl[1], bl[2], bl[3],
            br[0], br[1], br[2], br[3],
            ct[0], ct[1], ct[2], ct[3]);
    }
    return texture->handle;
}

static qboolean IsPickupEntityShaderName(const char *name) {
    return name != NULL &&
        (!Q_stricmpn(name, "models/powerups/health/", 23) ||
         !Q_stricmpn(name, "models/powerups/armor/", 22) ||
         !Q_stricmpn(name, "models/weapons2/", 16) ||
         !Q_stricmpn(name, "models/powerups/ammo/", 21));
}

/* Entity submission asks the shader map for the same MD3 shader names every
 * frame: once while measuring draw capacity, again while emitting draws, and
 * again from one-shot diagnostics. ShaderMap_LookupEntry is a linear scan over
 * the parsed scripts table, so repeated pickup/audit queries showed up as
 * Q_stricmp-heavy RE_RenderScene samples in Stage62. Keep a tiny direct-mapped
 * cache for entity-side lookups. The shader map is loaded once per process
 * (LoadAllShaders guards s_shaderMapLoaded), so cached entry pointers remain
 * stable across maps and vid_restart. */
#define ENTITY_SHADER_LOOKUP_CACHE_SIZE 512
typedef struct entityShaderLookupCache_s {
    qboolean valid;
    char name[MAX_QPATH];
    const metalShaderMap_t *entry;
} entityShaderLookupCache_t;

static entityShaderLookupCache_t s_entityShaderLookupCache[ENTITY_SHADER_LOOKUP_CACHE_SIZE];

static unsigned int EntityShaderLookupHash(const char *name) {
    unsigned int h = 2166136261u;
    const unsigned char *p = (const unsigned char *)name;
    while (p != NULL && *p != '\0') {
        unsigned char c = *p++;
        if (c >= 'A' && c <= 'Z') {
            c = (unsigned char)(c + ('a' - 'A'));
        }
        h ^= (unsigned int)c;
        h *= 16777619u;
    }
    return h;
}

static const metalShaderMap_t *EntityShaderLookupEntryCached(const char *name) {
    unsigned int slot;
    entityShaderLookupCache_t *cached;
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') {
        return NULL;
    }
    slot = EntityShaderLookupHash(name) & (ENTITY_SHADER_LOOKUP_CACHE_SIZE - 1);
    cached = &s_entityShaderLookupCache[slot];
    if (cached->valid && !Q_stricmp(cached->name, name)) {
        return cached->entry;
    }
    entry = ShaderMap_LookupEntry(name);
    cached->valid = qtrue;
    Q_strncpyz(cached->name, name, sizeof(cached->name));
    cached->entry = entry;
    return entry;
}

static qboolean WorldMapPathIsClassicEffectLayer(const char *path) {
    if (path == NULL || path[0] == '\0') return qfalse;
    return (!Q_stricmpn(path, "textures/sfx/", 13) ||
            !Q_stricmpn(path, "textures/liquids/", 17)) ? qtrue : qfalse;
}

static qboolean PBRMaterialHasWorldSidecar(const q3_pbr_material_t *m) {
    if (m == NULL || Q3PBRMaterialIsMissSentinel(m) || m->albedo == NULL) return qfalse;
    if (m->normal != NULL || m->roughness != NULL || m->metallic != NULL ||
        m->emissive != NULL || m->height != NULL) {
        return qtrue;
    }
    if (m->roughness_constant >= 0.0f || m->metallic_constant >= 0.0f) {
        return qtrue;
    }
    return qfalse;
}

static qboolean TextureHandleHasWorldPBRSidecar(qhandle_t handle) {
    const metalTexture_t *tex;
    if (handle == 0) return qfalse;
    tex = FindTextureByHandle(handle);
    if (tex == NULL) return qfalse;
    return PBRMaterialHasWorldSidecar((const q3_pbr_material_t *)tex->pbrMaterial);
}

static qhandle_t WorldShaderNamedPBRHandle(const char *shaderName,
                                           const metalShaderMap_t *entry) {
    const q3_pbr_material_t *material;
    metalTexture_t *texture;
    qhandle_t handle;

    /* Multi-stage world materials must resolve by their owning shader before
     * any shared stage texture. q3_pbr_lookup_by_name preserves the existing
     * full-path -> full-path-alias -> stem/alias tiers. RegisterTexture keeps
     * a distinct handle named for the owner; explicitly stamp the selected
     * record so the stage texture's hash/name cannot replace it. */
    if (shaderName == NULL || shaderName[0] == '\0' ||
        entry == NULL || entry->stageCount <= 1) {
        return 0;
    }
    material = q3_pbr_lookup_by_name(shaderName);
    if (material == NULL) return 0;

    handle = RegisterTexture(shaderName);
    texture = FindTextureByHandle(handle);
    if (texture == NULL || Q_stricmp(texture->name, shaderName) != 0) {
        return 0;
    }
    texture->pbrMaterial = material;
    return handle;
}

static const Q3MetalStage *WorldShaderClassicDiffuseStage(const metalShaderMap_t *entry) {
    int s;
    if (entry == NULL || entry->stageCount <= 1) return NULL;

    /* A filter stage is the strongest generic signal for a concrete Q3
     * diffuse layer: stock shaders commonly multiply it over an env/effect
     * underlay and/or the lightmap. Prefer the last such layer. */
    for (s = entry->stageCount - 1; s >= 0; --s) {
        const Q3MetalStage *st = &entry->stages[s];
        if (st->useLightmap || st->mapPath[0] == '\0' || st->tcGen == 1) continue;
        if (st->blendMode == 3) return st;
    }

    /* Otherwise take the last non-additive concrete layer. Additive and
     * subtractive stages are overlays, not a stable diffuse substitute. */
    for (s = entry->stageCount - 1; s >= 0; --s) {
        const Q3MetalStage *st = &entry->stages[s];
        if (st->useLightmap || st->mapPath[0] == '\0' || st->tcGen == 1) continue;
        if (st->blendMode == 1 || st->blendMode == 4 || st->blendMode == 5) continue;
        return st;
    }

    return NULL;
}

static qhandle_t WorldShaderClassicDiffuseHandle(const char *shaderName,
                                                 const metalShaderMap_t *entry,
                                                 const char **outSourcePath) {
    const Q3MetalStage *stage;
    metalTexture_t *base;
    metalTexture_t *aliasTexture;
    qhandle_t baseHandle;
    char alias[MAX_QPATH];

    if (outSourcePath != NULL) *outSourcePath = NULL;
    if (shaderName == NULL || shaderName[0] == '\0' ||
        entry == NULL || entry->stageCount <= 1) {
        return 0;
    }
    /* This fallback is only for an absent owner record. If an owner exists,
     * its authored selection must win even if a later registration problem
     * prevents WorldShaderNamedPBRHandle from returning its handle. */
    if (q3_pbr_lookup_by_name(shaderName) != NULL) return 0;

    stage = WorldShaderClassicDiffuseStage(entry);
    if (stage == NULL) return 0;
    baseHandle = RegisterTexture(stage->mapPath);
    base = FindTextureByHandle(baseHandle);
    if (base == NULL || base->rgbaBytes == NULL || base->isWhite) return 0;

    /* The owner shader can be an un-authored intensity variant while its
     * selected diffuse stage is a fully authored PBR surface (light1_3000
     * -> light1, proto_light_2k -> proto_light, etc.). Preserve that stage's
     * real handle so its albedo/normal/metallic/emissive remain reachable.
     * Shared classic FX layers still require the isolated MISS alias below. */
    if (!WorldMapPathIsClassicEffectLayer(stage->mapPath) &&
        TextureHandleHasWorldPBRSidecar(baseHandle)) {
        if (outSourcePath != NULL) *outSourcePath = stage->mapPath;
        return baseHandle;
    }

    /* Use a distinct material handle that shares the classic diffuse pixels
     * but deliberately caches a PBR miss. Pointing at baseHandle directly
     * would let that shared stage's name/hash select another owner's authored
     * albedo, reproducing the hijack under a different stage name. */
    Com_sprintf(alias, sizeof(alias), "*world-classic:%u", (unsigned)baseHandle);
    aliasTexture = FindTextureByName(alias);
    if (aliasTexture == NULL) {
        aliasTexture = AllocTextureSlot();
        if (aliasTexture == NULL) return 0;
        Q_strncpyz(aliasTexture->name, alias, sizeof(aliasTexture->name));
        aliasTexture->width = base->width;
        aliasTexture->height = base->height;
        aliasTexture->rgbaBytes = base->rgbaBytes;
        aliasTexture->generation = base->generation;
        aliasTexture->pbrMaterial = Q3_PBR_MATERIAL_MISS_SENTINEL;
    }
    if (outSourcePath != NULL) *outSourcePath = stage->mapPath;
    return aliasTexture->handle;
}

static qhandle_t WorldShaderOwnerPBRHandle(const metalShaderMap_t *entry) {
    int s;
    if (entry == NULL || entry->stageCount <= 1) return 0;

    /* Prefer the last concrete, non-FX, non-lightmap stage. Several stock Q3
     * shaders put animated sfx overlays first and the actual world material
     * later (q3dm6 blocks18cgeomtrnx: fireswirl2blue -> blocks18cgeomtrnx).
     * RTX Remix keys the PBR material to that concrete world texture. */
    for (s = entry->stageCount - 1; s >= 0; --s) {
        const Q3MetalStage *st = &entry->stages[s];
        const q3_pbr_material_t *m;
        qhandle_t h;
        if (st->useLightmap || st->mapPath[0] == '\0') continue;
        if (WorldMapPathIsClassicEffectLayer(st->mapPath)) continue;
        m = q3_pbr_lookup_by_name(st->mapPath);
        if (!PBRMaterialHasWorldSidecar(m)) continue;
        h = RegisterTexture(st->mapPath);
        if (h != 0) return h;
    }

    return 0;
}

static int EntityPickupStageDrawCount(const char *shaderName) {
    const metalShaderMap_t *entry;
    int i, count = 0;
    if (!IsPickupEntityShaderName(shaderName)) return 0;
    entry = EntityShaderLookupEntryCached(shaderName);
    if (entry == NULL || entry->stageCount <= 1) return 0;
    for (i = 0; i < entry->stageCount; ++i) {
        if (!entry->stages[i].useLightmap && entry->stages[i].mapPath[0] != '\0') count++;
    }
    return count;
}

static void CopyStageMetadataToTexture(metalTexture_t *texture, const Q3MetalStage *stage) {
    int i;
    texture->blendMode = stage->blendMode;
    texture->alphaFunc = stage->alphaFunc;
    texture->tcGenEnv = (stage->tcGen == 1);
    texture->rgbGen = stage->rgbGen;
    texture->rgbGenExplicit = stage->rgbGenExplicit;
    texture->alphaGen = stage->alphaGen;
    texture->rgbWaveFunc = stage->rgbWaveFunc;
    texture->rgbWaveBase = stage->rgbWaveBase;
    texture->rgbWaveAmp = stage->rgbWaveAmp;
    texture->rgbWavePhase = stage->rgbWavePhase;
    texture->rgbWaveFreq = stage->rgbWaveFreq;
    texture->alphaWaveFunc = stage->alphaWaveFunc;
    texture->alphaWaveBase = stage->alphaWaveBase;
    texture->alphaWaveAmp = stage->alphaWaveAmp;
    texture->alphaWavePhase = stage->alphaWavePhase;
    texture->alphaWaveFreq = stage->alphaWaveFreq;
    texture->rgbConstColor[0] = stage->rgbConstColor[0];
    texture->rgbConstColor[1] = stage->rgbConstColor[1];
    texture->rgbConstColor[2] = stage->rgbConstColor[2];
    texture->alphaConst = stage->alphaConst;
    texture->tcModCount = stage->tcModCount;
    for (i = 0; i < Q3_MAX_TCMODS; ++i) texture->tcMods[i] = stage->tcMods[i];
    texture->wrapClampMode = stage->wrapClampMode;
    texture->deformWaveFunc  = (int)stage->deformWaveFunc;
    texture->deformWaveDiv   = stage->deformWaveDiv;
    texture->deformWaveBase  = stage->deformWaveBase;
    texture->deformWaveAmp   = stage->deformWaveAmp;
    texture->deformWavePhase = stage->deformWavePhase;
    texture->deformWaveFreq  = stage->deformWaveFreq;
}

static qhandle_t RegisterEntityStageTexture(const char *shaderName, int stageIndex) {
    const metalShaderMap_t *entry = EntityShaderLookupEntryCached(shaderName);
    const Q3MetalStage *stage;
    char alias[MAX_QPATH];
    qhandle_t baseHandle;
    metalTexture_t *base;
    metalTexture_t *texture;

    if (entry == NULL || stageIndex < 0 || stageIndex >= entry->stageCount) return 0;
    stage = &entry->stages[stageIndex];
    if (stage->useLightmap || stage->mapPath[0] == '\0') return 0;

    Com_sprintf(alias, sizeof(alias), "*entity-stage:%d:%s", stageIndex, shaderName);
    texture = FindTextureByName(alias);
    if (texture != NULL) return texture->handle;

    baseHandle = RegisterTexture(stage->mapPath);
    base = FindTextureByHandle(baseHandle);
    if (base == NULL || base->rgbaBytes == NULL) return 0;

    texture = AllocTextureSlot();
    if (texture == NULL) return 0;
    Q_strncpyz(texture->name, alias, sizeof(texture->name));
    texture->width = base->width;
    texture->height = base->height;
    texture->rgbaBytes = base->rgbaBytes;
    texture->generation = base->generation;
    CopyStageMetadataToTexture(texture, stage);
    return texture->handle;
}

static qboolean EntityShaderHasAnimatedStages(const char *name) {
    const metalShaderMap_t *entry = EntityShaderLookupEntryCached(name);
    if (entry == NULL) return qfalse;
    for (int i = 0; i < entry->stageCount; ++i) {
        if (entry->stages[i].animFrameCount > 0) return qtrue;
    }
    return qfalse;
}

static int EntitySpriteStageDrawCount(qhandle_t shaderHandle) {
    metalTexture_t *tex = FindTextureByHandle(shaderHandle);
    if (tex == NULL || tex->name[0] == '\0') return 1;
    const metalShaderMap_t *entry = EntityShaderLookupEntryCached(tex->name);
    int count = 0;
    if (entry != NULL) {
        for (int i = 0; i < entry->stageCount; i++) {
            const Q3MetalStage *s = &entry->stages[i];
            if (!s->useLightmap && (s->mapPath[0] != '\0' || s->animFrameCount > 0)) count++;
        }
    }
    return count > 0 ? count : 1;
}

static qhandle_t RegisterSpriteStageTexture(qhandle_t shaderHandle, int stageIndex, float shaderTime) {
    metalTexture_t *tex = FindTextureByHandle(shaderHandle);
    if (tex == NULL || tex->name[0] == '\0') return 0;
    const metalShaderMap_t *entry = EntityShaderLookupEntryCached(tex->name);
    if (entry == NULL || stageIndex < 0 || stageIndex >= entry->stageCount) return 0;
    const Q3MetalStage *stage = &entry->stages[stageIndex];
    if (stage->useLightmap) return 0;

    const char *path = stage->mapPath;
    shaderTime = Q3MetalRenderer_DiagnosticShaderTime(shaderTime);
    if (stage->animFrameCount > 0) {
        float fps = stage->animFps > 0.0f ? stage->animFps : 8.0f;
        int frame = (int)(fmaxf(shaderTime, 0.0f) * fps) % stage->animFrameCount;
        path = stage->animFrames[frame];
    }
    if (path[0] == '\0') return 0;

    qhandle_t baseHandle = RegisterTexture(path);
    metalTexture_t *base = FindTextureByHandle(baseHandle);
    if (base == NULL || base->rgbaBytes == NULL) return 0;

    char alias[MAX_QPATH];
    Com_sprintf(alias, sizeof(alias), "*sprite-stage:%d:%d:%u",
                (int)shaderHandle, stageIndex, (unsigned)baseHandle);
    metalTexture_t *texture = FindTextureByName(alias);
    if (texture != NULL) return texture->handle;

    texture = AllocTextureSlot();
    if (texture == NULL) return 0;
    Q_strncpyz(texture->name, alias, sizeof(texture->name));
    texture->width = base->width;
    texture->height = base->height;
    texture->rgbaBytes = base->rgbaBytes;
    texture->generation = base->generation;
    CopyStageMetadataToTexture(texture, stage);
    /* Explicit identity has no dependency on cgame shaderRGBA. */
    if (texture->rgbGen == 0) {
        texture->rgbGen = 4;
        texture->rgbConstColor[0] = texture->rgbConstColor[1] = texture->rgbConstColor[2] = 1.0f;
    }
    texture->pbrMaterial = Q3_PBR_MATERIAL_MISS_SENTINEL;
    return texture->handle;
}

static qboolean EntityTextureWantsExplicitIdentityFullbright(qhandle_t textureHandle,
                                                             const char *shaderName) {
    const metalTexture_t *tex = FindTextureByHandle(textureHandle);
    const metalShaderMap_t *entry;
    if (tex == NULL || tex->rgbGen != 0 || !tex->rgbGenExplicit) return qfalse;
    if (shaderName != NULL && shaderName[0] != '\0') {
        entry = EntityShaderLookupEntryCached(shaderName);
        if (entry != NULL && entry->stageCount > 1) return qfalse;
    }
    return qtrue;
}

static void EmitEntityFullbrightAudit(const char *shaderName, qhandle_t textureHandle) {
    static char seen[32][MAX_QPATH];
    static int seenCount = 0;
    const metalTexture_t *tex;
    const char *key;
    int i;
    char stored[MAX_QPATH];
    tex = FindTextureByHandle(textureHandle);
    key = (shaderName != NULL && shaderName[0] != '\0') ? shaderName :
          (tex != NULL ? tex->name : "(unknown)");
    for (i = 0; i < seenCount; ++i) {
        if (!Q_stricmp(seen[i], key)) return;
    }
    if (seenCount < (int)(sizeof(seen) / sizeof(seen[0]))) {
        Q_strncpyz(seen[seenCount++], key, sizeof(seen[0]));
    }
    Q_strncpyz(stored, key, sizeof(stored));
    MetalTelemetryPrintf("metal_entity_rgbgen", PRINT_ALL,
        "[Q3-ENTITY-RGBGEN] explicit identity fullbright shader='%s' tex='%s' handle=%u\n",
        stored, tex != NULL ? tex->name : "(no-tex)", (unsigned)textureHandle);
}

static void EmitMetalEntityStageAudit(const char *shaderName, const char *source) {
    const metalShaderMap_t *entry;
    char auditName[MAX_QPATH];
    int s;
    if (!s_worldMapAuditActive || shaderName == NULL || shaderName[0] == '\0') {
        return;
    }
    MetalAuditShaderName(shaderName, auditName, sizeof(auditName));
    if (AuditAlreadySeen(s_entityStageAuditSeen, s_entityStageAuditSeenCount, auditName)) {
        return;
    }
    entry = EntityShaderLookupEntryCached(shaderName);
    if (entry == NULL || entry->stageCount <= 0) {
        return;
    }
    if (AuditSeen(s_entityStageAuditSeen, &s_entityStageAuditSeenCount,
                  METAL_ENTITY_STAGE_AUDIT_MAX, auditName)) {
        return;
    }
    for (s = 0; s < entry->stageCount; ++s) {
        const Q3MetalStage *st = &entry->stages[s];
        MetalTelemetryPrintf("metal_entity_stage_audit", PRINT_ALL,
            "[metal-entity-stage-audit] shader=%s source=%s stage=%d img=%s lm=%d srcBlend=%s dstBlend=%s rgbGen=%s alphaFunc=%d tcGen=%s tcMods=%d depthW=%d cull=%s\n",
            auditName,
            (source != NULL && source[0] != '\0') ? source : "entity",
            s,
            st->mapPath[0] ? st->mapPath : "(none)",
            st->useLightmap ? 1 : 0,
            MetalSrcBlendName(st->blendMode),
            MetalDstBlendName(st->blendMode),
            MetalRgbGenName(st->rgbGen),
            st->alphaFunc,
            MetalTcGenName(st->tcGen),
            st->tcModCount,
            st->depthWrite,
            MetalCullName(entry->cullMode));
    }
}

static void EmitMetalEntityStageAuditForHandle(qhandle_t textureHandle, const char *source) {
    const metalTexture_t *tex = FindTextureByHandle(textureHandle);
    if (tex == NULL) {
        return;
    }
    EmitMetalEntityStageAudit(tex->name, source);
}

static uint32_t EntityFlagsForTexture(qhandle_t textureHandle, uint32_t flags, qboolean allowFxFallback) {
    const metalTexture_t *tex = FindTextureByHandle(textureHandle);
    if (tex == NULL) return flags;
    if (tex->blendMode == 1) flags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE;
    else if (tex->blendMode == 2) flags |= Q3_METAL_ENTITY_DRAWFLAG_ALPHA;
    else if (tex->blendMode == 3) flags |= Q3_METAL_ENTITY_DRAWFLAG_FILTER;
    else if (tex->blendMode == 4) flags |= Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT;
    else if (tex->blendMode == 5) flags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL;
    else if (allowFxFallback) {
        const char *n = tex->name;
        if (n[0] != '\0' &&
            (!Q_stricmpn(n, "models/weaphits/", 16) ||
             !Q_stricmpn(n, "sprites/", 8) ||
             !Q_stricmpn(n, "gfx/damage/", 11) ||
             !Q_stricmpn(n, "gfx/misc/", 9))) {
            flags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE;
        }
    }
    if (tex->tcGenEnv) flags |= Q3_METAL_ENTITY_DRAWFLAG_TCGEN_ENV;
    if (tex->polygonOffset) flags |= Q3_METAL_ENTITY_DRAWFLAG_POLYGON_OFFSET;
    /* Sampler-wrap routing. Three triggers force clampToEdge:
     *   1. Explicit `clampmap` directive in the shader script
     *      (wrapClampMode == 1). Always clamps. HUD icons, dlight
     *      projection discs, deliberate clamp content.
     *   2. Animated tcMod (scroll / rotate / etc) on a non-environment
     *      `tcGen base` stage. These are 2D-billboard sprites where the
     *      animated UVs WILL go outside [0,1] and Q3 reference relies on
     *      transparent border padding to fade out via clamp. With repeat
     *      the wrap exposes the sprite quad's polygon edges (visible
     *      on plasma bolts, gauntlet fx, muzzle-flash sprites).
     *   3. (rule 2 explicitly EXCLUDES tcGen environment) Chrome shells
     *      with animated tcMod (quad damage breathing shell, megahealth
     *      orb) MUST stay on repeat — the envmap is seamless and clamp
     *      would freeze the shimmer at the edge texel.
     *
     * Logic table:
     *   wrapClampMode=1                  → CLAMP (rule 1)
     *   tcMods>0 && !tcGenEnv            → CLAMP (rule 2)
     *   tcMods>0 &&  tcGenEnv            → repeat (chrome shell)
     *   tcMods=0 (static)                → repeat (typical world / model
     *                                       textures, also any unanimated
     *                                       clampmap stage handled by rule 1) */
    if (tex->wrapClampMode ||
        (tex->tcModCount > 0 && !tex->tcGenEnv)) {
        flags |= Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP;
    }
    return flags;
}

static int MetalRailCvarInteger(const char *name, int fallback) {
    cvar_t *cv = ri.Cvar_Get(name, va("%d", fallback), CVAR_ARCHIVE);
    return (cv != NULL && cv->integer > 0) ? cv->integer : fallback;
}

static float MetalRailCvarValue(const char *name, float fallback) {
    cvar_t *cv = ri.Cvar_Get(name, va("%g", fallback), CVAR_ARCHIVE);
    return (cv != NULL && cv->value > 0.0f) ? cv->value : fallback;
}

static void MetalSetEntityVertex(uint32_t index, const vec3_t xyz,
                                 float s, float t,
                                 float r, float g, float b, float a) {
    s_entityVertices[index].position[0] = xyz[0];
    s_entityVertices[index].position[1] = xyz[1];
    s_entityVertices[index].position[2] = xyz[2];
    s_entityVertices[index].texCoord[0] = s;
    s_entityVertices[index].texCoord[1] = t;
    s_entityVertices[index].color[0] = r;
    s_entityVertices[index].color[1] = g;
    s_entityVertices[index].color[2] = b;
    s_entityVertices[index].color[3] = a;
    s_entityVertices[index].normal[0] = 0.0f;
    s_entityVertices[index].normal[1] = 0.0f;
    s_entityVertices[index].normal[2] = 0.0f;
    s_entityVertices[index].lightmapTexCoord[0] = 0.0f;
    s_entityVertices[index].lightmapTexCoord[1] = 0.0f;
}

static void MetalEmitRailCore(uint32_t *vertexCursor,
                              uint32_t *indexCursor,
                              const vec3_t start,
                              const vec3_t end,
                              const vec3_t up,
                              float len,
                              float spanWidth,
                              float r,
                              float g,
                              float b,
                              float a) {
    uint32_t vbase = *vertexCursor;
    vec3_t p0, p1, p2, p3;
    float t = len / 256.0f;

    VectorMA(start, spanWidth, up, p0);
    VectorMA(start, -spanWidth, up, p1);
    VectorMA(end, spanWidth, up, p2);
    VectorMA(end, -spanWidth, up, p3);

    MetalSetEntityVertex(vbase + 0, p0, 0.0f, 0.0f, r * 0.25f, g * 0.25f, b * 0.25f, a);
    MetalSetEntityVertex(vbase + 1, p1, 0.0f, 1.0f, r, g, b, a);
    MetalSetEntityVertex(vbase + 2, p2, t,    0.0f, r, g, b, a);
    MetalSetEntityVertex(vbase + 3, p3, t,    1.0f, r, g, b, a);

    s_entityIndices[*indexCursor + 0] = vbase + 0;
    s_entityIndices[*indexCursor + 1] = vbase + 1;
    s_entityIndices[*indexCursor + 2] = vbase + 2;
    s_entityIndices[*indexCursor + 3] = vbase + 2;
    s_entityIndices[*indexCursor + 4] = vbase + 1;
    s_entityIndices[*indexCursor + 5] = vbase + 3;

    *vertexCursor += 4;
    *indexCursor += 6;
}

static int MetalScenePolyFogIndex(const polyVert_t *verts, int numVerts) {
    vec3_t bounds[2];
    int i;
    int fogIndex;

    if (!s_world.loaded || s_worldFogCount <= 0 || verts == NULL || numVerts <= 0) {
        return -1;
    }

    VectorCopy(verts[0].xyz, bounds[0]);
    VectorCopy(verts[0].xyz, bounds[1]);
    for (i = 1; i < numVerts; ++i) {
        AddPointToBounds(verts[i].xyz, bounds[0], bounds[1]);
    }

    for (fogIndex = 0; fogIndex < s_worldFogCount; ++fogIndex) {
        const metalWorldFog_t *fog = &s_worldFogs[fogIndex];
        if (!fog->hasBounds) {
            continue;
        }
        if (bounds[1][0] >= fog->bounds[0][0] &&
            bounds[1][1] >= fog->bounds[0][1] &&
            bounds[1][2] >= fog->bounds[0][2] &&
            bounds[0][0] <= fog->bounds[1][0] &&
            bounds[0][1] <= fog->bounds[1][1] &&
            bounds[0][2] <= fog->bounds[1][2]) {
            return fogIndex;
        }
    }

    return -1;
}

/* Match the reference alias-model fog selection.  MD3 entities do not carry
 * a BSP surface fog number, so the renderer tests the interpolated frame
 * sphere against each authored fog volume. */
static uint32_t MetalMD3FogIndex(const md3Header_t *header,
                                 const refEntity_t *entity,
                                 int frameIndex,
                                 qboolean hasWorldModel) {
    const md3Frame_t *frame;
    vec3_t center;
    vec3_t localOrigin;
    float radius;
    int fogIndex;
    int axis;

    if (!hasWorldModel || header == NULL || entity == NULL ||
        header->numFrames <= 0 || s_worldFogCount <= 0) {
        return Q3_METAL_NO_FOG;
    }
    if (frameIndex < 0 || frameIndex >= header->numFrames) {
        frameIndex = 0;
    }
    frame = (const md3Frame_t *)((const byte *)header + header->ofsFrames) + frameIndex;
    VectorAdd(entity->origin, frame->localOrigin, localOrigin);
    VectorSubtract(frame->bounds[1], frame->bounds[0], center);
    radius = 0.5f * VectorLength(center);

    for (fogIndex = 0; fogIndex < s_worldFogCount; ++fogIndex) {
        const metalWorldFog_t *fog = &s_worldFogs[fogIndex];
        if (!fog->hasColor || !fog->hasBounds) {
            continue;
        }
        for (axis = 0; axis < 3; ++axis) {
            if (localOrigin[axis] - radius >= fog->bounds[1][axis] ||
                localOrigin[axis] + radius <= fog->bounds[0][axis]) {
                break;
            }
        }
        if (axis == 3) {
            return (uint32_t)fogIndex;
        }
    }
    return Q3_METAL_NO_FOG;
}

static qhandle_t EnsureTimHellBaseTexture(void) {
    if (s_timHellBaseTextureHandle == 0) {
        s_timHellBaseTextureHandle = RegisterTexture("textures/skies/killsky_1");
    }
    return s_timHellBaseTextureHandle != 0 ? s_timHellBaseTextureHandle : EnsureSkyTexture();
}

static qhandle_t EnsureTimHellAddTexture(void) {
    if (s_timHellAddTextureHandle == 0) {
        s_timHellAddTextureHandle = RegisterTexture("textures/skies/killsky_2");
    }
    return s_timHellAddTextureHandle != 0 ? s_timHellAddTextureHandle : EnsureSkyTexture();
}

static void PushStretchPicVertex(float x, float y, float s, float t, const float *rgba) {
    Q3MetalVertex *vertex;
    if (s_vertexCount >= Q3_METAL_MAX_VERTICES) {
        return;
    }

    vertex = &s_vertices[s_vertexCount++];
    vertex->position[0] = x;
    vertex->position[1] = y;
    vertex->texCoord[0] = s;
    vertex->texCoord[1] = t;
    CopyColor(vertex->color, rgba);
}

/* Parallel BSP world (see block below LoadWorldMapData) — forward decl. */
static void BspFreeWorld(void);

static void FreeWorldMapData(void) {
    /* Preserve generation across the reset so Swift's cachedWorldGeneration
     * check invalidates on every map change. Without this, Com_Memset resets
     * generation to 0 and the subsequent LoadWorldMapData bump lands on 1
     * for every map — Swift then keeps the previous map's MTLBuffer and the
     * new map's draw commands index into stale geometry. */
    uint32_t savedGeneration = s_world.generation;
    if (s_world.vertices != NULL) {
        ri.Free(s_world.vertices);
    }
    if (s_world.indices != NULL) {
        ri.Free(s_world.indices);
    }
    if (s_world.draws != NULL) {
        ri.Free(s_world.draws);
    }
    if (s_world.visibleDraws != NULL) {
        ri.Free(s_world.visibleDraws);
    }
    if (s_world.probeDraws != NULL) {
        ri.Free(s_world.probeDraws);
    }
    if (s_world.probeDrawStamps != NULL) {
        ri.Free(s_world.probeDrawStamps);
    }
    if (s_world.batches != NULL) {
        ri.Free(s_world.batches);
    }
    if (s_world.batchIndices != NULL) {
        ri.Free(s_world.batchIndices);
    }
    if (s_world.batchEntries != NULL) {
        ri.Free(s_world.batchEntries);
    }
    if (s_world.batchWriteCursors != NULL) {
        ri.Free(s_world.batchWriteCursors);
    }
    if (s_world.surfaceDrawRanges != NULL) {
        ri.Free(s_world.surfaceDrawRanges);
    }
    if (s_world.animShaderSlots != NULL) {
        ri.Free(s_world.animShaderSlots);
    }
    if (s_world.inlineModels != NULL) {
        ri.Free(s_world.inlineModels);
    }
    if (s_worldLightmapHandles != NULL) {
        ri.Free(s_worldLightmapHandles);
        s_worldLightmapHandles = NULL;
    }
    s_worldLightmapCount = 0;
    s_worldFogCount = 0;
    s_worldFlareCount = 0;
    s_flareTextureHandle = 0;
    Com_Memset(s_worldFlares, 0, sizeof(s_worldFlares));
    Com_Memset(s_worldFogs, 0, sizeof(s_worldFogs));
    Com_Memset(s_worldFogsPublic, 0, sizeof(s_worldFogsPublic));
    Com_Memset(&s_world, 0, sizeof(s_world));
    s_world.generation = savedGeneration;

    /* Parallel BSP tree cleanup — additive, map-scoped. */
    BspFreeWorld();
    ResetMetalWorldAudits();
}

static void FreeEntitySceneData(void) {
    if (s_entityVertices != NULL) {
        ri.Free(s_entityVertices);
        s_entityVertices = NULL;
    }
    if (s_entityIndices != NULL) {
        ri.Free(s_entityIndices);
        s_entityIndices = NULL;
    }
    if (s_entityDraws != NULL) {
        ri.Free(s_entityDraws);
        s_entityDraws = NULL;
    }

    s_entityVertexCount = 0;
    s_entityIndexCount = 0;
    s_entityDrawCount = 0;
    s_entityVertexCapacity = 0;
    s_entityIndexCapacity = 0;
    s_entityDrawCapacity = 0;
}

static void FreeModelData(void) {
    int i;
    for (i = 0; i < Q3_METAL_MAX_MODELS; ++i) {
        if (s_models[i].inUse && s_models[i].md3 != NULL) {
            ri.Free(s_models[i].md3);
            s_models[i].md3 = NULL;
        }
    }
    Com_Memset(s_models, 0, sizeof(s_models));
    s_nextModelHandle = 1;
}

static qboolean EnsureEntitySceneCapacity(uint32_t vertexCount, uint32_t indexCount, uint32_t drawCount) {
    /* Multi-scene: the pool grows across scenes within a frame, so
     * realloc must preserve existing data. vertexCount/indexCount/drawCount
     * here are CUMULATIVE counts the caller wants to be able to address. */
    if (vertexCount > s_entityVertexCapacity) {
        Q3MetalEntityVertex *newVertices = ri.Malloc(vertexCount * sizeof(*newVertices));
        if (newVertices == NULL) {
            return qfalse;
        }
        /* Zero-init so non-MD3 emit paths (sprites, beams, flares,
         * synthetic overlays) leave normal[] at 0 — the fragment then
         * falls back to the dfdx/dfdy flat face normal. */
        Com_Memset(newVertices, 0, vertexCount * sizeof(*newVertices));
        if (s_entityVertices != NULL) {
            Com_Memcpy(newVertices, s_entityVertices,
                       s_entityVertexCapacity * sizeof(*newVertices));
            ri.Free(s_entityVertices);
        }
        s_entityVertices = newVertices;
        s_entityVertexCapacity = vertexCount;
    }

    if (indexCount > s_entityIndexCapacity) {
        uint32_t *newIndices = ri.Malloc(indexCount * sizeof(*newIndices));
        if (newIndices == NULL) {
            return qfalse;
        }
        if (s_entityIndices != NULL) {
            Com_Memcpy(newIndices, s_entityIndices,
                       s_entityIndexCapacity * sizeof(*newIndices));
            ri.Free(s_entityIndices);
        }
        s_entityIndices = newIndices;
        s_entityIndexCapacity = indexCount;
    }

    if (drawCount > s_entityDrawCapacity) {
        Q3MetalEntityDrawCmd *newDraws = ri.Malloc(drawCount * sizeof(*newDraws));
        if (newDraws == NULL) {
            return qfalse;
        }
        if (s_entityDraws != NULL) {
            Com_Memcpy(newDraws, s_entityDraws,
                       s_entityDrawCapacity * sizeof(*newDraws));
            ri.Free(s_entityDraws);
        }
        s_entityDraws = newDraws;
        s_entityDrawCapacity = drawCount;
    }

    return qtrue;
}

static float ByteToVisibleColor(byte value) {
    float normalized = (float)value / 255.0f;
    return 0.25f + normalized * 0.75f;
}

#define Q3_METAL_PATCH_SUBDIVISIONS_DEFAULT 16

static void LerpDrawVert(const drawVert_t *a, const drawVert_t *b, drawVert_t *out) {
    int i;

    for (i = 0; i < 3; ++i) {
        out->xyz[i] = 0.5f * (a->xyz[i] + b->xyz[i]);
        out->normal[i] = 0.5f * (a->normal[i] + b->normal[i]);
    }
    for (i = 0; i < 2; ++i) {
        out->st[i] = 0.5f * (a->st[i] + b->st[i]);
        out->lightmap[i] = 0.5f * (a->lightmap[i] + b->lightmap[i]);
    }
    for (i = 0; i < 4; ++i) {
        out->color.rgba[i] = (byte)(((int)a->color.rgba[i] + (int)b->color.rgba[i]) >> 1);
    }
}

static void EvalQuadraticDrawVert(const drawVert_t *a, const drawVert_t *b, const drawVert_t *c, float t, drawVert_t *out) {
    drawVert_t ab;
    drawVert_t bc;
    drawVert_t result;
    float omt = 1.0f - t;
    int i;

    for (i = 0; i < 3; ++i) {
        ab.xyz[i] = omt * a->xyz[i] + t * b->xyz[i];
        bc.xyz[i] = omt * b->xyz[i] + t * c->xyz[i];
        ab.normal[i] = omt * a->normal[i] + t * b->normal[i];
        bc.normal[i] = omt * b->normal[i] + t * c->normal[i];
    }
    for (i = 0; i < 2; ++i) {
        ab.st[i] = omt * a->st[i] + t * b->st[i];
        bc.st[i] = omt * b->st[i] + t * c->st[i];
        ab.lightmap[i] = omt * a->lightmap[i] + t * b->lightmap[i];
        bc.lightmap[i] = omt * b->lightmap[i] + t * c->lightmap[i];
    }
    for (i = 0; i < 4; ++i) {
        ab.color.rgba[i] = (byte)(omt * a->color.rgba[i] + t * b->color.rgba[i]);
        bc.color.rgba[i] = (byte)(omt * b->color.rgba[i] + t * c->color.rgba[i]);
    }

    LerpDrawVert(&ab, &bc, &result);

    for (i = 0; i < 3; ++i) {
        out->xyz[i] = omt * ab.xyz[i] + t * bc.xyz[i];
        out->normal[i] = omt * ab.normal[i] + t * bc.normal[i];
    }
    for (i = 0; i < 2; ++i) {
        out->st[i] = omt * ab.st[i] + t * bc.st[i];
        out->lightmap[i] = omt * ab.lightmap[i] + t * bc.lightmap[i];
    }
    for (i = 0; i < 4; ++i) {
        out->color.rgba[i] = (byte)(omt * ab.color.rgba[i] + t * bc.color.rgba[i]);
    }
}

/* Forward decl: SampleLightgrid is defined later in this file. EmitWorldVertex
 * needs it to compute per-vertex lightingDiffuse at world load. */
static void SampleLightgrid(const vec3_t worldPos, vec3_t outAmbient, vec3_t outDirected, vec3_t outLightDir);

static void EmitWorldVertex(Q3MetalWorldVertex *dest, const drawVert_t *source) {
    dest->position[0] = LittleFloat(source->xyz[0]);
    dest->position[1] = LittleFloat(source->xyz[1]);
    dest->position[2] = LittleFloat(source->xyz[2]);
    dest->texCoord[0] = LittleFloat(source->st[0]);
    dest->texCoord[1] = LittleFloat(source->st[1]);
    dest->lightmapTexCoord[0] = LittleFloat(source->lightmap[0]);
    dest->lightmapTexCoord[1] = LittleFloat(source->lightmap[1]);
    /* drawVert_t.normal is filled by q3map2 for face/trisurf and by
     * BspMakeMeshNormals for grid patches. Copy through verbatim so the
     * fragment shader can do smooth env-map reflections on curved
     * surfaces. */
    dest->normal[0] = LittleFloat(source->normal[0]);
    dest->normal[1] = LittleFloat(source->normal[1]);
    dest->normal[2] = LittleFloat(source->normal[2]);
    dest->color[0] = ByteToVisibleColor(source->color.rgba[0]);
    dest->color[1] = ByteToVisibleColor(source->color.rgba[1]);
    dest->color[2] = ByteToVisibleColor(source->color.rgba[2]);
    dest->color[3] = 1.0f;
    /* Default to zero — `BakeAutospriteCenters` overwrites for the
     * subset of vertices belonging to autosprite quads. Vertex shader
     * detects "no autosprite" via length(autospriteCenter.xyz) ≈ 0. */
    dest->autospriteCenter[0] = 0.0f;
    dest->autospriteCenter[1] = 0.0f;
    dest->autospriteCenter[2] = 0.0f;
    dest->autospriteCenter[3] = 0.0f;
    dest->autospriteLongAxis[0] = 0.0f;
    dest->autospriteLongAxis[1] = 0.0f;
    dest->autospriteLongAxis[2] = 0.0f;
    dest->autospriteLongAxis[3] = 0.0f;
    /* CGEN_LIGHTING_DIFFUSE per-vertex: sample the BSP lightgrid at
     * this vertex's world position and Lambert against its normal.
     * Mirrors ioq3 R_LightForPoint + RB_CalcDiffuseColor (ent->ambient +
     * ent->directed * max(0, dot(N, L))) applied to world surfaces.
     * Returns identity when the lightgrid isn't loaded — same fallback
     * SampleLightgrid uses internally. */
    {
        vec3_t worldPos, vNormal, ambient, directed, lightDir;
        float incoming;
        int c;
        worldPos[0] = dest->position[0];
        worldPos[1] = dest->position[1];
        worldPos[2] = dest->position[2];
        vNormal[0] = dest->normal[0];
        vNormal[1] = dest->normal[1];
        vNormal[2] = dest->normal[2];
        SampleLightgrid(worldPos, ambient, directed, lightDir);
        incoming = DotProduct(vNormal, lightDir);
        if (incoming < 0.0f) incoming = 0.0f;
        for (c = 0; c < 3; ++c) {
            float v = ambient[c] + directed[c] * incoming;
            if (v > 1.0f) v = 1.0f;
            dest->lightingDiffuse[c] = v;
        }
    }
}

static void LoadWorldLightmaps(const dheader_t *header, const char *mapName) {
    const byte *lightmapBytes;
    int lumpLength;
    int lightmapCount;
    int i;

    lumpLength = LittleLong(header->lumps[LUMP_LIGHTMAPS].filelen);
    if (lumpLength <= 0) {
        return;
    }

    lightmapCount = lumpLength / (LIGHTMAP_WIDTH * LIGHTMAP_HEIGHT * 3);
    if (lightmapCount <= 0) {
        return;
    }

    s_worldLightmapHandles = ri.Malloc(lightmapCount * sizeof(*s_worldLightmapHandles));
    if (s_worldLightmapHandles == NULL) {
        return;
    }
    Com_Memset(s_worldLightmapHandles, 0, lightmapCount * sizeof(*s_worldLightmapHandles));
    s_worldLightmapCount = lightmapCount;
    lightmapBytes = (const byte *)header + LittleLong(header->lumps[LUMP_LIGHTMAPS].fileofs);

    /* Mirror ioquake3's R_ColorShiftLightingBytes: Q3 lightmaps are
     * authored at half brightness (raw bytes mostly 0..127) expecting
     * the renderer to upscale by 2^(r_mapOverBrightBits - r_overBright-
     * Bits) at load time. With the stock cvars (mapOverBright=2,
     * overBright=1) that's a single left-shift per channel. Without
     * this, sampled lightmap values stay in the ~0.25-0.5 range and
     * the world renders ~60% too dark even with the shader-side
     * saturate(lightmap * 2) multiply.
     *
     * r_mapOverBrightBits is an archived cvar (default 2); r_over-
     * BrightBits defaults to 1. We read them via Cvar_VariableIntegerValue
     * so the cvar-block overrides in ios_main.m flow through naturally. */
    {
        int mapOverbright = ri.Cvar_VariableIntegerValue("r_mapOverBrightBits");
        int frameOverbright = ri.Cvar_VariableIntegerValue("r_overBrightBits");
        /* CANONICAL PC Q3 reference math: shift = mapOverbright - frameOverbright.
         * At stock cvars (mapOverbright=2, overBright=1) this is a single
         * left-shift = 2x boost per channel, which matches the GL_RGB_SCALE=2
         * that PC Q3 applied at the lightmap texture unit. The earlier `+1`
         * added an extra 2x on top to compensate for fragment-side scaling
         * that's been removed elsewhere — but it pushed the world ~2x brighter
         * than PC reference. Easy to spot in q3dm1: the previous "+1" path
         * blew out the rocket arena ceiling lights into pure white. PC stock
         * keeps them as a hot but distinct yellow.
         *
         * OLED-side visibility lift happens via r_gamma=1.15 in the cmdline
         * (small midtone bump, doesn't wash anything out). Lightmap math
         * stays at the PC reference shift so highlights don't clip and
         * darker corners still have the right relative contrast curve. */
        int shift = mapOverbright - frameOverbright;
        if (shift < 0) shift = 0; /* we never downshift — behaviour matches stock path 122-138 */
        for (i = 0; i < lightmapCount; ++i) {
            byte *rgba = ri.Malloc(LIGHTMAP_WIDTH * LIGHTMAP_HEIGHT * 4);
            const byte *source = lightmapBytes + i * LIGHTMAP_WIDTH * LIGHTMAP_HEIGHT * 3;
            int pixel;
            char lightmapName[MAX_QPATH];

            if (rgba == NULL) {
                break;
            }

            for (pixel = 0; pixel < LIGHTMAP_WIDTH * LIGHTMAP_HEIGHT; ++pixel) {
                int r = source[pixel * 3 + 0] << shift;
                int g = source[pixel * 3 + 1] << shift;
                int b = source[pixel * 3 + 2] << shift;
                /* Normalize by color instead of clamping to white so
                 * we preserve color balance on lit surfaces (same as
                 * R_ColorShiftLightingBytes lines 127-133). */
                int maxc = r > g ? r : g;
                if (b > maxc) maxc = b;
                if (maxc > 255) {
                    r = r * 255 / maxc;
                    g = g * 255 / maxc;
                    b = b * 255 / maxc;
                }
                rgba[pixel * 4 + 0] = (byte)r;
                rgba[pixel * 4 + 1] = (byte)g;
                rgba[pixel * 4 + 2] = (byte)b;
                rgba[pixel * 4 + 3] = 255;
            }

            Com_sprintf(lightmapName, sizeof(lightmapName), "*lightmap:%s:%d", mapName, i);
            s_worldLightmapHandles[i] = RegisterRawTexture(lightmapName, rgba, LIGHTMAP_WIDTH, LIGHTMAP_HEIGHT);
        }
    }
}

static qboolean IsSupportedWorldSurface(const dsurface_t *surface, int drawVertCount, int drawIndexCount) {
    int surfaceType = LittleLong(surface->surfaceType);
    int firstVert = LittleLong(surface->firstVert);
    int numVerts = LittleLong(surface->numVerts);
    int firstIndex = LittleLong(surface->firstIndex);
    int numIndexes = LittleLong(surface->numIndexes);

    if (surfaceType == MST_PLANAR || surfaceType == MST_TRIANGLE_SOUP) {
        if (numVerts <= 0 || numIndexes < 3) {
            return qfalse;
        }
        if (firstVert < 0 || firstIndex < 0 || firstVert + numVerts > drawVertCount || firstIndex + numIndexes > drawIndexCount) {
            return qfalse;
        }
        return qtrue;
    }

    if (surfaceType == MST_PATCH) {
        int patchWidth = LittleLong(surface->patchWidth);
        int patchHeight = LittleLong(surface->patchHeight);

        if (numVerts <= 0 || firstVert < 0 || firstVert + numVerts > drawVertCount) {
            return qfalse;
        }
        if (patchWidth < 3 || patchHeight < 3 || (patchWidth & 1) == 0 || (patchHeight & 1) == 0) {
            return qfalse;
        }
        if (patchWidth * patchHeight > numVerts) {
            return qfalse;
        }
        return qtrue;
    }

    return qfalse;
}

static qboolean BuildFallbackSceneView(vec3_t vieworg, vec3_t axis0, vec3_t axis1, vec3_t axis2, float *fovX, float *fovY) {
    vec3_t viewAngles;
    float aspect;

    if (!s_world.loaded || !cl.snap.valid) {
        return qfalse;
    }

    vieworg[0] = cl.snap.ps.origin[0];
    vieworg[1] = cl.snap.ps.origin[1];
    vieworg[2] = cl.snap.ps.origin[2] + cl.snap.ps.viewheight;

    VectorCopy(cl.viewangles, viewAngles);
    if (VectorCompare(viewAngles, vec3_origin)) {
        VectorCopy(cl.snap.ps.viewangles, viewAngles);
    }

    {
        vec3_t axes[3];
        AnglesToAxis(viewAngles, axes);
        VectorCopy(axes[0], axis0);
        VectorCopy(axes[1], axis1);
        VectorCopy(axes[2], axis2);
    }

    *fovX = 90.0f;
    aspect = s_glConfig.vidHeight > 0 ? (float)s_glConfig.vidWidth / (float)s_glConfig.vidHeight : (2796.0f / 1290.0f);
    *fovY = atanf(tanf((*fovX) * (float)M_PI / 360.0f) / aspect) * 360.0f / (float)M_PI;
    return qtrue;
}

static qboolean LoadMD3ModelData(const char *modName, void *buffer, int fileSize, md3Header_t **outModel) {
    int i;
    int j;
    md3Header_t *pinmodel;
    md3Header_t *hdr;
    md3Frame_t *frame;
    md3Tag_t *tag;
    md3Surface_t *surf;
    uint32_t version;
    uint32_t size;
    uint32_t bytesToEnd;

    *outModel = NULL;
    if (buffer == NULL || fileSize <= 0) {
        ri.Printf(PRINT_WARNING, "Metal model: '%s' rejected: no data (fileSize=%d)\n", modName, fileSize);
        return qfalse;
    }
    if ((uint32_t)fileSize < sizeof(md3Header_t)) {
        ri.Printf(PRINT_WARNING, "Metal model: '%s' rejected: file too small for MD3 header (fileSize=%d, need>=%u)\n",
            modName, fileSize, (unsigned)sizeof(md3Header_t));
        return qfalse;
    }

    pinmodel = (md3Header_t *)buffer;
    version = LittleLong(pinmodel->version);
    ri.Printf(PRINT_DEVELOPER, "Metal model: inspecting '%s' (fileSize=%d, version=%u)\n", modName, fileSize, version);
    if (version != MD3_VERSION) {
        ri.Printf(PRINT_WARNING, "Metal model: %s has wrong version (%u should be %u)\n", modName, version, MD3_VERSION);
        return qfalse;
    }

    size = LittleLong(pinmodel->ofsEnd);
    if (size == 0 || size > (uint32_t)fileSize) {
        ri.Printf(PRINT_WARNING, "Metal model: '%s' rejected: corrupted header (ofsEnd=%u, fileSize=%d)\n",
            modName, size, fileSize);
        return qfalse;
    }

    hdr = ri.Malloc(size);
    if (hdr == NULL) {
        return qfalse;
    }
    Com_Memcpy(hdr, buffer, size);

    LL(hdr->ident);
    LL(hdr->version);
    LL(hdr->flags);
    LL(hdr->numFrames);
    LL(hdr->numTags);
    LL(hdr->numSurfaces);
    LL(hdr->numSkins);
    LL(hdr->ofsFrames);
    LL(hdr->ofsTags);
    LL(hdr->ofsSurfaces);
    LL(hdr->ofsEnd);

    if (hdr->numFrames < 1 || hdr->numSurfaces < 0 ||
        hdr->ofsFrames > size || hdr->ofsTags > size || hdr->ofsSurfaces > size) {
        ri.Printf(PRINT_WARNING,
            "Metal model: '%s' rejected: invalid header ranges (frames=%d tags=%d surfaces=%d ofsFrames=%d ofsTags=%d ofsSurfaces=%d size=%u)\n",
            modName, hdr->numFrames, hdr->numTags, hdr->numSurfaces,
            hdr->ofsFrames, hdr->ofsTags, hdr->ofsSurfaces, size);
        ri.Free(hdr);
        return qfalse;
    }

    frame = (md3Frame_t *)((byte *)hdr + hdr->ofsFrames);
    for (i = 0; i < hdr->numFrames; ++i, ++frame) {
        frame->radius = LittleFloat(frame->radius);
        for (j = 0; j < 3; ++j) {
            frame->bounds[0][j] = LittleFloat(frame->bounds[0][j]);
            frame->bounds[1][j] = LittleFloat(frame->bounds[1][j]);
            frame->localOrigin[j] = LittleFloat(frame->localOrigin[j]);
        }
    }

    tag = (md3Tag_t *)((byte *)hdr + hdr->ofsTags);
    for (i = 0; i < hdr->numTags * hdr->numFrames; ++i, ++tag) {
        tag->name[sizeof(tag->name) - 1] = '\0';
        for (j = 0; j < 3; ++j) {
            tag->origin[j] = LittleFloat(tag->origin[j]);
            tag->axis[0][j] = LittleFloat(tag->axis[0][j]);
            tag->axis[1][j] = LittleFloat(tag->axis[1][j]);
            tag->axis[2][j] = LittleFloat(tag->axis[2][j]);
        }
    }

    surf = (md3Surface_t *)((byte *)hdr + hdr->ofsSurfaces);
    for (i = 0; i < hdr->numSurfaces; ++i) {
        md3Shader_t *shader;
        md3Triangle_t *tri;
        md3St_t *st;
        md3XyzNormal_t *xyz;

        bytesToEnd = size - (uint32_t)((byte *)surf - (byte *)hdr);
        if (bytesToEnd < sizeof(*surf)) {
            ri.Printf(PRINT_WARNING,
                "Metal model: '%s' rejected: surface %d truncated before header (bytesToEnd=%u need>=%u)\n",
                modName, i, bytesToEnd, (unsigned)sizeof(*surf));
            ri.Free(hdr);
            return qfalse;
        }

        LL(surf->ident);
        LL(surf->flags);
        LL(surf->numFrames);
        LL(surf->numShaders);
        LL(surf->numVerts);
        LL(surf->numTriangles);
        LL(surf->ofsTriangles);
        LL(surf->ofsShaders);
        LL(surf->ofsSt);
        LL(surf->ofsXyzNormals);
        LL(surf->ofsEnd);

        if (surf->ofsTriangles > bytesToEnd || surf->ofsShaders > bytesToEnd ||
            surf->ofsSt > bytesToEnd || surf->ofsXyzNormals > bytesToEnd || surf->ofsEnd > bytesToEnd) {
            ri.Printf(PRINT_WARNING,
                "Metal model: '%s' rejected: surface %d has invalid offsets (tri=%d shaders=%d st=%d xyz=%d end=%d bytesToEnd=%u)\n",
                modName, i, surf->ofsTriangles, surf->ofsShaders, surf->ofsSt,
                surf->ofsXyzNormals, surf->ofsEnd, bytesToEnd);
            ri.Free(hdr);
            return qfalse;
        }

        surf->name[sizeof(surf->name) - 1] = '\0';
        Q_strlwr(surf->name);

        shader = (md3Shader_t *)((byte *)surf + surf->ofsShaders);
        for (j = 0; j < surf->numShaders; ++j, ++shader) {
            shader->name[sizeof(shader->name) - 1] = '\0';
        }

        tri = (md3Triangle_t *)((byte *)surf + surf->ofsTriangles);
        for (j = 0; j < surf->numTriangles; ++j, ++tri) {
            LL(tri->indexes[0]);
            LL(tri->indexes[1]);
            LL(tri->indexes[2]);
        }

        st = (md3St_t *)((byte *)surf + surf->ofsSt);
        for (j = 0; j < surf->numVerts; ++j, ++st) {
            st->st[0] = LittleFloat(st->st[0]);
            st->st[1] = LittleFloat(st->st[1]);
        }

        xyz = (md3XyzNormal_t *)((byte *)surf + surf->ofsXyzNormals);
        for (j = 0; j < surf->numVerts * surf->numFrames; ++j, ++xyz) {
            xyz->xyz[0] = LittleShort(xyz->xyz[0]);
            xyz->xyz[1] = LittleShort(xyz->xyz[1]);
            xyz->xyz[2] = LittleShort(xyz->xyz[2]);
            xyz->normal = LittleShort(xyz->normal);
        }

        surf = (md3Surface_t *)((byte *)surf + surf->ofsEnd);
    }

    *outModel = hdr;
    ri.Printf(PRINT_ALL, "Metal model: loaded '%s' frames=%d tags=%d surfaces=%d\n",
        modName, hdr->numFrames, hdr->numTags, hdr->numSurfaces);
    return qtrue;
}

static qboolean TryRegisterModelPath(const char *name, metalModel_t *modelSlot) {
    void *fileBuffer;
    int fileSize;
    md3Header_t *md3;

    fileSize = ri.FS_ReadFile(name, &fileBuffer);
    if (fileSize <= 0 || fileBuffer == NULL) {
        ri.Printf(PRINT_DEVELOPER, "Metal model: '%s' not present in pk3 (optional, fileSize=%d)\n",
            name, fileSize);
        return qfalse;
    }

    if (!LoadMD3ModelData(name, fileBuffer, fileSize, &md3)) {
        ri.FS_FreeFile(fileBuffer);
        return qfalse;
    }

    ri.FS_FreeFile(fileBuffer);
    Q_strncpyz(modelSlot->name, name, sizeof(modelSlot->name));
    modelSlot->md3 = md3;
    return qtrue;
}

static qhandle_t RegisterInlineBrushModel(const char *name) {
    int idx;
    metalModel_t *existing;
    metalModel_t *modelSlot;

    if (name == NULL || name[0] != '*' || name[1] == '\0') {
        return 0;
    }

    idx = atoi(name + 1);
    if (idx <= 0 || idx >= s_world.inlineModelCount || s_world.inlineModels == NULL) {
        return 0;
    }

    existing = FindModelByName(name);
    if (existing != NULL) {
        return existing->handle;
    }

    modelSlot = AllocModelSlot();
    if (modelSlot == NULL) {
        ri.Printf(PRINT_WARNING, "Metal model: model registry full, dropping inline '%s'\n", name);
        return 0;
    }

    Q_strncpyz(modelSlot->name, name, sizeof(modelSlot->name));
    modelSlot->md3 = NULL;
    modelSlot->inlineModelIndex = idx;
    if (MetalRenderAuditEnabled()) {
        const metalInlineModel_t *im = &s_world.inlineModels[idx];
        ri.Printf(PRINT_ALL,
                  "[Q3-BMODEL] registered %s surfaces=%d..%d bounds=(%.0f %.0f %.0f)-(%.0f %.0f %.0f)\n",
                  name,
                  im->firstSurface,
                  im->firstSurface + im->numSurfaces - 1,
                  im->mins[0], im->mins[1], im->mins[2],
                  im->maxs[0], im->maxs[1], im->maxs[2]);
    }
    return modelSlot->handle;
}

static qhandle_t ResolveAndRegisterModel(const char *name) {
    metalModel_t *existing;
    metalModel_t *modelSlot;
    char candidate[MAX_QPATH];

    if (name != NULL && name[0] == '*') {
        return RegisterInlineBrushModel(name);
    }

    existing = FindModelByName(name);
    if (existing != NULL) {
        return existing->handle;
    }

    modelSlot = AllocModelSlot();
    if (modelSlot == NULL) {
        ri.Printf(PRINT_WARNING, "Metal model: model registry full, dropping '%s'\n", name);
        return 0;
    }

    if (TryRegisterModelPath(name, modelSlot)) {
        return modelSlot->handle;
    }

    if (COM_GetExtension(name)[0] == '\0') {
        Com_sprintf(candidate, sizeof(candidate), "%s.md3", name);
        if (TryRegisterModelPath(candidate, modelSlot)) {
            Q_strncpyz(modelSlot->name, name, sizeof(modelSlot->name));
            return modelSlot->handle;
        }
    }

    Com_Memset(modelSlot, 0, sizeof(*modelSlot));
    /* Suppress warnings for known-optional model references that the
     * stock Q3 engine silently ignores:
     *   - '*N' sentinels (cgame registers '*1','*2',… as placeholder
     *     model handles; they're not filesystem paths).
     *   - weapons2/<weapon>/<weapon>_barrel.md3 — the barrel MD3 is a
     *     TAG-attached sub-part that only exists for gauntlet,
     *     machinegun, bfg. Other weapons simply don't have one.
     *   - players/james, players/characters/james — bot roster entry
     *     whose model was never shipped in any pak (see cycle 1).
     * Returning 0 here keeps the caller's lookup correct; we just
     * don't spam the log. Any OTHER missing model still prints, so
     * real loading bugs stay visible. */
    {
        const char *barrel = strstr(name, "_barrel.md3");
        const char *weap2 = strstr(name, "models/weapons2/");
        qboolean silent = qfalse;
        if (name[0] == '*') silent = qtrue;
        else if (barrel != NULL && weap2 != NULL && weap2 < barrel) silent = qtrue;
        else if (strstr(name, "players/james/") != NULL) silent = qtrue;
        else if (strstr(name, "players/characters/james/") != NULL) silent = qtrue;
        if (!silent) {
            ri.Printf(PRINT_WARNING, "Metal model: failed to load '%s'\n", name);
        }
    }
    return 0;
}

/*
===============================================================================
BSP lightgrid — per-entity ambient + directed lighting.

Loads LUMP_LIGHTGRID (15). Each cell is 8 bytes:
    byte ambient[3]    0..255 RGB ambient
    byte directed[3]   0..255 RGB directed
    byte latLong[2]    packed direction: lat*255/(2π), long*255/(2π)

Cells are laid out in Z-Y-X order at a regular grid sized by
worldspawn's `gridsize` (default (64,64,128)). The grid origin and
bounds are derived from the world BSP's model 0 mins/maxs.

SampleLightgrid does trilinear interpolation across 8 neighboring
cells and returns normalized (0..1) ambient/directed plus a
normalized lightDir. SetupEntityLighting uses the entity's
`lightingOrigin` (falls back to `origin`) as the sample point.
===============================================================================
*/

static void LoadLightgrid(const dheader_t *header, const dmodel_t *worldModel) {
    int lumpLen = LittleLong(header->lumps[LUMP_LIGHTGRID].filelen);
    int lumpOfs = LittleLong(header->lumps[LUMP_LIGHTGRID].fileofs);
    const byte *lumpData;
    int i, expectedCells, expectedBytes;
    vec3_t mins, maxs;

    s_world.lightGrid = NULL;
    s_world.lightGridBounds[0] = 0;
    s_world.lightGridBounds[1] = 0;
    s_world.lightGridBounds[2] = 0;

    if (lumpLen <= 0 || worldModel == NULL) {
        ri.Printf(PRINT_DEVELOPER, "Metal lightgrid: lump empty or no world model\n");
        return;
    }

    /* Stock Q3 default cell size. Some maps override via worldspawn
     * `gridsize` but parsing entities is out of scope for this pass;
     * default covers q3dm1 and nearly all stock maps. */
    s_world.lightGridSize[0] = 64.0f;
    s_world.lightGridSize[1] = 64.0f;
    s_world.lightGridSize[2] = 128.0f;

    for (i = 0; i < 3; ++i) {
        mins[i] = worldModel->mins[i];
        maxs[i] = worldModel->maxs[i];
    }

    /* Grid origin at the first cell boundary inside the map, grid
     * bounds at the last boundary inside. Matches stock Q3's
     * R_LoadLightGrid derivation. */
    for (i = 0; i < 3; ++i) {
        s_world.lightGridOrigin[i] = s_world.lightGridSize[i] * ceilf(mins[i] / s_world.lightGridSize[i]);
        {
            float maxBound = s_world.lightGridSize[i] * floorf(maxs[i] / s_world.lightGridSize[i]);
            s_world.lightGridBounds[i] = (int)((maxBound - s_world.lightGridOrigin[i]) / s_world.lightGridSize[i]) + 1;
        }
        if (s_world.lightGridBounds[i] < 1) {
            s_world.lightGridBounds[i] = 1;
        }
    }

    expectedCells = s_world.lightGridBounds[0] * s_world.lightGridBounds[1] * s_world.lightGridBounds[2];
    expectedBytes = expectedCells * 8;

    if (lumpLen != expectedBytes) {
        ri.Printf(PRINT_WARNING,
            "Metal lightgrid: size mismatch (%d bytes, expected %d for %dx%dx%d grid); disabling\n",
            lumpLen, expectedBytes,
            s_world.lightGridBounds[0], s_world.lightGridBounds[1], s_world.lightGridBounds[2]);
        s_world.lightGridBounds[0] = 0;
        return;
    }

    lumpData = (const byte *)header + lumpOfs;
    s_world.lightGrid = lumpData;

    ri.Printf(PRINT_ALL,
        "Metal lightgrid: loaded %dx%dx%d grid (%d cells, origin=(%.0f,%.0f,%.0f))\n",
        s_world.lightGridBounds[0], s_world.lightGridBounds[1], s_world.lightGridBounds[2],
        expectedCells,
        s_world.lightGridOrigin[0], s_world.lightGridOrigin[1], s_world.lightGridOrigin[2]);
}

static void SampleLightgrid(const vec3_t worldPos, vec3_t outAmbient, vec3_t outDirected, vec3_t outLightDir) {
    vec3_t pos;
    float fx, fy, fz, tx, ty, tz;
    int ix, iy, iz, dx, dy, dz;
    vec3_t ambient = {0, 0, 0};
    vec3_t directed = {0, 0, 0};
    vec3_t dir = {0, 0, 0};

    /* Sensible fallback when grid unavailable — dim ambient, straight-up
     * light from above. Keeps entities visible without blowing highlights. */
    outAmbient[0] = outAmbient[1] = outAmbient[2] = 0.5f;
    outDirected[0] = outDirected[1] = outDirected[2] = 0.5f;
    outLightDir[0] = 0.0f;
    outLightDir[1] = 0.0f;
    outLightDir[2] = 1.0f;

    if (s_world.lightGrid == NULL || s_world.lightGridBounds[0] < 1) {
        return;
    }

    VectorSubtract(worldPos, s_world.lightGridOrigin, pos);
    fx = pos[0] / s_world.lightGridSize[0];
    fy = pos[1] / s_world.lightGridSize[1];
    fz = pos[2] / s_world.lightGridSize[2];

    ix = (int)floorf(fx);
    iy = (int)floorf(fy);
    iz = (int)floorf(fz);
    tx = fx - ix;
    ty = fy - iy;
    tz = fz - iz;

    for (dz = 0; dz <= 1; ++dz) {
        for (dy = 0; dy <= 1; ++dy) {
            for (dx = 0; dx <= 1; ++dx) {
                int x = ix + dx;
                int y = iy + dy;
                int z = iz + dz;
                const byte *cell;
                float w, lat, lng;
                vec3_t l;

                if (x < 0 || y < 0 || z < 0 ||
                    x >= s_world.lightGridBounds[0] ||
                    y >= s_world.lightGridBounds[1] ||
                    z >= s_world.lightGridBounds[2]) {
                    continue;
                }

                cell = s_world.lightGrid + 8 * (x +
                    y * s_world.lightGridBounds[0] +
                    z * s_world.lightGridBounds[0] * s_world.lightGridBounds[1]);

                w = (dx ? tx : (1.0f - tx)) *
                    (dy ? ty : (1.0f - ty)) *
                    (dz ? tz : (1.0f - tz));

                ambient[0] += cell[0] * w;
                ambient[1] += cell[1] * w;
                ambient[2] += cell[2] * w;
                directed[0] += cell[3] * w;
                directed[1] += cell[4] * w;
                directed[2] += cell[5] * w;

                /* Q3 lat/long direction encoding:
                 *   lat byte → 0..2π latitude
                 *   long byte → 0..2π longitude
                 *   dir = (cos(lat)sin(long), sin(lat)sin(long), cos(long)) */
                lat = (float)cell[7] * ((float)M_PI * 2.0f / 255.0f);
                lng = (float)cell[6] * ((float)M_PI * 2.0f / 255.0f);
                l[0] = cosf(lat) * sinf(lng);
                l[1] = sinf(lat) * sinf(lng);
                l[2] = cosf(lng);

                dir[0] += l[0] * w;
                dir[1] += l[1] * w;
                dir[2] += l[2] * w;
            }
        }
    }

    VectorNormalize(dir);

    outAmbient[0]  = ambient[0]  / 255.0f;
    outAmbient[1]  = ambient[1]  / 255.0f;
    outAmbient[2]  = ambient[2]  / 255.0f;
    outDirected[0] = directed[0] / 255.0f;
    outDirected[1] = directed[1] / 255.0f;
    outDirected[2] = directed[2] / 255.0f;
    outLightDir[0] = dir[0];
    outLightDir[1] = dir[1];
    outLightDir[2] = dir[2];
}

/* Given a refEntity_t, compute ambient + directed + lightDir at its
 * lighting origin (falls back to origin if lightingOrigin is zero). */
static void SetupEntityLighting(const refEntity_t *ent,
                                vec3_t outAmbient,
                                vec3_t outDirected,
                                vec3_t outLightDir) {
    vec3_t origin;
    int c;
    /* Stock Q3 identityLight = 1 / (1 << r_overBrightBits). At default
     * r_overBrightBits=1, identityLight = 0.5 — the minimum per-channel
     * ambient that guarantees models never render black in dim lightgrid
     * cells. Matches tr_light.c's post-sample ambient floor. Without it,
     * pickups in dark rooms (q3dm1 railgun alcove etc.) sample 0.02
     * ambient and stay invisible even after NdotL kicks in. */
    const float kAmbientFloor = 0.5f;

    if (ent->lightingOrigin[0] != 0.0f ||
        ent->lightingOrigin[1] != 0.0f ||
        ent->lightingOrigin[2] != 0.0f) {
        VectorCopy(ent->lightingOrigin, origin);
    } else {
        VectorCopy(ent->origin, origin);
    }
    SampleLightgrid(origin, outAmbient, outDirected, outLightDir);

    for (c = 0; c < 3; ++c) {
        if (outAmbient[c] < kAmbientFloor) {
            outAmbient[c] = kAmbientFloor;
        }
    }
}

/* ==========================================================================
 * PARALLEL BSP WORLD — strict upstream layout (ioquake3 renderer/)
 *
 * These structs + loaders mirror ioq3 tr_local.h/tr_bsp.c/tr_curve.c exactly.
 * They run alongside the existing Metal draw pipeline without disturbing it:
 * the Metal pipeline drives on-screen rendering from the flattened
 * Q3MetalWorldDrawCmd stream; this parallel tree is populated from the same
 * BSP and exists so R_MarkFragments can BSP-traverse and per-surface clip
 * impact polygons.
 *
 * Struct names are prefixed `bsp*` to avoid colliding with any future port
 * of the full ioq3 renderer into this translation unit. Layouts MATCH
 * upstream (see renderer/tr_local.h lines 652..833). All field names and
 * semantics are preserved for faithful R_MarkFragments port.
 * ========================================================================== */

#include <limits.h>

#ifndef BSP_VERTEXSIZE
#define BSP_VERTEXSIZE 8
#endif
#define BSP_MAX_FACE_POINTS 1024
#define BSP_MAX_GRID_SIZE   65
#define BSP_MAX_PATCH_SIZE  32

typedef enum {
    BSP_SF_BAD,
    BSP_SF_SKIP,
    BSP_SF_FACE,
    BSP_SF_GRID,
    BSP_SF_TRIANGLES,
    BSP_SF_POLY,
    BSP_SF_MD3,
    BSP_SF_MDR,
    BSP_SF_IQM,
    BSP_SF_FLARE,
    BSP_SF_ENTITY,
    BSP_SF_NUM_SURFACE_TYPES,
    BSP_SF_MAX = 0x7fffffff
} bspSurfaceType_t;

typedef struct {
    int surfaceFlags;
    int contentFlags;
} bspShader_t;

typedef struct bspMsurface_s {
    int                 viewCount;
    uint32_t            metalVisibleStamp;
    bspShader_t         *shader;
    int                 fogIndex;
    vec3_t              bounds[2];
    qboolean            boundsValid;
    bspSurfaceType_t    *data;
} bspMsurface_t;

typedef struct {
    bspSurfaceType_t    surfaceType;
    cplane_t            plane;
    int                 numPoints;
    int                 numIndices;
    int                 ofsIndices;
    float               points[1][BSP_VERTEXSIZE];
} bspSrfSurfaceFace_t;

typedef struct bspSrfGridMesh_s {
    bspSurfaceType_t    surfaceType;
    vec3_t              meshBounds[2];
    vec3_t              localOrigin;
    float               meshRadius;
    vec3_t              lodOrigin;
    float               lodRadius;
    int                 lodFixed;
    int                 lodStitched;
    int                 width, height;
    float               *widthLodError;
    float               *heightLodError;
    drawVert_t          verts[1];
} bspSrfGridMesh_t;

typedef struct {
    bspSurfaceType_t    surfaceType;
    vec3_t              bounds[2];
    vec3_t              localOrigin;
    float               radius;
    int                 numIndexes;
    int                 *indexes;
    int                 numVerts;
    drawVert_t          *verts;
} bspSrfTriangles_t;

typedef struct {
    bspSurfaceType_t    surfaceType;
    vec3_t              origin;
    vec3_t              normal;
    vec3_t              color;
} bspSrfFlare_t;

typedef struct bspMnode_s {
    int                 contents;
    int                 visframe;
    vec3_t              mins, maxs;
    struct bspMnode_s   *parent;
    cplane_t            *plane;
    struct bspMnode_s   *children[2];
    int                 cluster;
    int                 area;
    bspMsurface_t       **firstmarksurface;
    int                 nummarksurfaces;
} bspMnode_t;

static struct {
    qboolean        loaded;
    int             numplanes;
    cplane_t        *planes;
    int             numnodes;
    int             numDecisionNodes;
    bspMnode_t      *nodes;
    int             numsurfaces;
    bspMsurface_t   *surfaces;
    int             nummarksurfaces;
    bspMsurface_t   **marksurfaces;
    int             numClusters;
    int             numShaders;
    bspShader_t     *shaders;
    /* Linear pool for variable-size surface structs (face/grid/tri payload).
     * Allocated once, freed once — mirrors ioq3's Hunk_Alloc usage pattern
     * but on our ri.Malloc heap. */
    byte            *blobPool;
    size_t          blobUsed;
    size_t          blobCap;
} s_bspWorld;

static int      s_bspViewCount;
static cvar_t   *r_marksOnTriangleMeshes;
static cvar_t   *r_subdivisions_bsp;

static void *BspBlobAlloc(size_t bytes) {
    void *p;
    bytes = (bytes + 15u) & ~(size_t)15u;
    if (s_bspWorld.blobUsed + bytes > s_bspWorld.blobCap) return NULL;
    p = s_bspWorld.blobPool + s_bspWorld.blobUsed;
    s_bspWorld.blobUsed += bytes;
    Com_Memset(p, 0, bytes);
    return p;
}

static float BspClampDenorm(float v) {
    if (fabsf(v) > 0.0f && fabsf(v) < 1e-9f) return 0.0f;
    return v;
}

/* ---- tr_curve.c port (verbatim from ioquake3 renderer/tr_curve.c) ---- */

static void BspLerpDrawVert(drawVert_t *a, drawVert_t *b, drawVert_t *out) {
    out->xyz[0] = 0.5f * (a->xyz[0] + b->xyz[0]);
    out->xyz[1] = 0.5f * (a->xyz[1] + b->xyz[1]);
    out->xyz[2] = 0.5f * (a->xyz[2] + b->xyz[2]);
    out->st[0] = 0.5f * (a->st[0] + b->st[0]);
    out->st[1] = 0.5f * (a->st[1] + b->st[1]);
    out->lightmap[0] = 0.5f * (a->lightmap[0] + b->lightmap[0]);
    out->lightmap[1] = 0.5f * (a->lightmap[1] + b->lightmap[1]);
    out->color.rgba[0] = (a->color.rgba[0] + b->color.rgba[0]) >> 1;
    out->color.rgba[1] = (a->color.rgba[1] + b->color.rgba[1]) >> 1;
    out->color.rgba[2] = (a->color.rgba[2] + b->color.rgba[2]) >> 1;
    out->color.rgba[3] = (a->color.rgba[3] + b->color.rgba[3]) >> 1;
}

static void BspTranspose(int width, int height, drawVert_t ctrl[BSP_MAX_GRID_SIZE][BSP_MAX_GRID_SIZE]) {
    int i, j;
    drawVert_t temp;
    if (width > height) {
        for (i = 0; i < height; i++) {
            for (j = i + 1; j < width; j++) {
                if (j < height) {
                    temp = ctrl[j][i];
                    ctrl[j][i] = ctrl[i][j];
                    ctrl[i][j] = temp;
                } else {
                    ctrl[j][i] = ctrl[i][j];
                }
            }
        }
    } else {
        for (i = 0; i < width; i++) {
            for (j = i + 1; j < height; j++) {
                if (j < width) {
                    temp = ctrl[i][j];
                    ctrl[i][j] = ctrl[j][i];
                    ctrl[j][i] = temp;
                } else {
                    ctrl[i][j] = ctrl[j][i];
                }
            }
        }
    }
}

static void BspMakeMeshNormals(int width, int height, drawVert_t ctrl[BSP_MAX_GRID_SIZE][BSP_MAX_GRID_SIZE]) {
    int i, j, k, dist;
    vec3_t normal, sum, base, delta;
    int x, y;
    drawVert_t *dv;
    vec3_t around[8], temp;
    qboolean good[8];
    qboolean wrapWidth, wrapHeight;
    float len;
    static const int neighbors[8][2] = { {0,1},{1,1},{1,0},{1,-1},{0,-1},{-1,-1},{-1,0},{-1,1} };

    wrapWidth = qfalse;
    for (i = 0; i < height; i++) {
        VectorSubtract(ctrl[i][0].xyz, ctrl[i][width-1].xyz, delta);
        len = VectorLengthSquared(delta);
        if (len > 1.0f) break;
    }
    if (i == height) wrapWidth = qtrue;

    wrapHeight = qfalse;
    for (i = 0; i < width; i++) {
        VectorSubtract(ctrl[0][i].xyz, ctrl[height-1][i].xyz, delta);
        len = VectorLengthSquared(delta);
        if (len > 1.0f) break;
    }
    if (i == width) wrapHeight = qtrue;

    for (i = 0; i < width; i++) {
        for (j = 0; j < height; j++) {
            dv = &ctrl[j][i];
            VectorCopy(dv->xyz, base);
            for (k = 0; k < 8; k++) {
                VectorClear(around[k]);
                good[k] = qfalse;
                for (dist = 1; dist <= 3; dist++) {
                    x = i + neighbors[k][0] * dist;
                    y = j + neighbors[k][1] * dist;
                    if (wrapWidth) {
                        if (x < 0) x = width - 1 + x;
                        else if (x >= width) x = 1 + x - width;
                    }
                    if (wrapHeight) {
                        if (y < 0) y = height - 1 + y;
                        else if (y >= height) y = 1 + y - height;
                    }
                    if (x < 0 || x >= width || y < 0 || y >= height) break;
                    VectorSubtract(ctrl[y][x].xyz, base, temp);
                    if (VectorNormalize(temp) < 0.001f) continue;
                    good[k] = qtrue;
                    VectorCopy(temp, around[k]);
                    break;
                }
            }
            VectorClear(sum);
            for (k = 0; k < 8; k++) {
                if (!good[k] || !good[(k+1)&7]) continue;
                CrossProduct(around[(k+1)&7], around[k], normal);
                if (VectorNormalize(normal) < 0.001f) continue;
                VectorAdd(normal, sum, sum);
            }
            VectorNormalize2(sum, dv->normal);
            for (k = 0; k < 3; k++) dv->normal[k] = BspClampDenorm(dv->normal[k]);
        }
    }
}

static void BspInvertCtrl(int width, int height, drawVert_t ctrl[BSP_MAX_GRID_SIZE][BSP_MAX_GRID_SIZE]) {
    int i, j;
    drawVert_t temp;
    for (i = 0; i < height; i++) {
        for (j = 0; j < width/2; j++) {
            temp = ctrl[i][j];
            ctrl[i][j] = ctrl[i][width-1-j];
            ctrl[i][width-1-j] = temp;
        }
    }
}

static void BspInvertErrorTable(float errorTable[2][BSP_MAX_GRID_SIZE], int width, int height) {
    int i;
    float copy[2][BSP_MAX_GRID_SIZE];
    Com_Memcpy(copy, errorTable, sizeof(copy));
    for (i = 0; i < width; i++)  errorTable[1][i] = copy[0][i];
    for (i = 0; i < height; i++) errorTable[0][i] = copy[1][height-1-i];
}

static void BspPutPointsOnCurve(drawVert_t ctrl[BSP_MAX_GRID_SIZE][BSP_MAX_GRID_SIZE], int width, int height) {
    int i, j;
    drawVert_t prev, next;
    for (i = 0; i < width; i++) {
        for (j = 1; j < height; j += 2) {
            BspLerpDrawVert(&ctrl[j][i], &ctrl[j+1][i], &prev);
            BspLerpDrawVert(&ctrl[j][i], &ctrl[j-1][i], &next);
            BspLerpDrawVert(&prev, &next, &ctrl[j][i]);
        }
    }
    for (j = 0; j < height; j++) {
        for (i = 1; i < width; i += 2) {
            BspLerpDrawVert(&ctrl[j][i], &ctrl[j][i+1], &prev);
            BspLerpDrawVert(&ctrl[j][i], &ctrl[j][i-1], &next);
            BspLerpDrawVert(&prev, &next, &ctrl[j][i]);
        }
    }
}

static bspSrfGridMesh_t *BspCreateSurfaceGridMesh(int width, int height,
        drawVert_t ctrl[BSP_MAX_GRID_SIZE][BSP_MAX_GRID_SIZE],
        float errorTable[2][BSP_MAX_GRID_SIZE]) {
    int i, j, size;
    drawVert_t *vert;
    vec3_t tmpVec;
    bspSrfGridMesh_t *grid;

    size = (width * height - 1) * sizeof(drawVert_t) + sizeof(*grid);
    grid = (bspSrfGridMesh_t *)BspBlobAlloc(size);
    if (!grid) return NULL;
    grid->widthLodError  = (float *)BspBlobAlloc(width * sizeof(float));
    grid->heightLodError = (float *)BspBlobAlloc(height * sizeof(float));
    if (grid->widthLodError && grid->heightLodError) {
        Com_Memcpy(grid->widthLodError,  errorTable[0], width * sizeof(float));
        Com_Memcpy(grid->heightLodError, errorTable[1], height * sizeof(float));
    }
    grid->width = width;
    grid->height = height;
    grid->surfaceType = BSP_SF_GRID;
    ClearBounds(grid->meshBounds[0], grid->meshBounds[1]);
    for (i = 0; i < width; i++) {
        for (j = 0; j < height; j++) {
            vert = &grid->verts[j*width+i];
            *vert = ctrl[j][i];
            AddPointToBounds(vert->xyz, grid->meshBounds[0], grid->meshBounds[1]);
        }
    }
    VectorAdd(grid->meshBounds[0], grid->meshBounds[1], grid->localOrigin);
    VectorScale(grid->localOrigin, 0.5f, grid->localOrigin);
    VectorSubtract(grid->meshBounds[0], grid->localOrigin, tmpVec);
    grid->meshRadius = VectorLength(tmpVec);
    VectorCopy(grid->localOrigin, grid->lodOrigin);
    grid->lodRadius = grid->meshRadius;
    return grid;
}

static bspSrfGridMesh_t *BspSubdividePatchToGrid(int width, int height,
        drawVert_t points[BSP_MAX_PATCH_SIZE*BSP_MAX_PATCH_SIZE]) {
    int i, j, k, l, n, t;
    drawVert_t prev, next, mid;
    float len, maxLen;
    drawVert_t ctrl[BSP_MAX_GRID_SIZE][BSP_MAX_GRID_SIZE];
    float errorTable[2][BSP_MAX_GRID_SIZE];
    float subdivisionsValue = (r_subdivisions_bsp != NULL) ? r_subdivisions_bsp->value : 1.0f;

    Com_Memset(&prev, 0, sizeof(prev));
    Com_Memset(&next, 0, sizeof(next));
    Com_Memset(&mid, 0, sizeof(mid));
    for (i = 0; i < width; i++)
        for (j = 0; j < height; j++)
            ctrl[j][i] = points[j*width+i];

    for (n = 0; n < 2; n++) {
        for (j = 0; j < BSP_MAX_GRID_SIZE; j++) errorTable[n][j] = 0;
        for (j = 0; j + 2 < width; j += 2) {
            maxLen = 0;
            for (i = 0; i < height; i++) {
                vec3_t midxyz, midxyz2, dir, projected;
                float d;
                for (l = 0; l < 3; l++)
                    midxyz[l] = (ctrl[i][j].xyz[l] + ctrl[i][j+1].xyz[l] * 2 + ctrl[i][j+2].xyz[l]) * 0.25f;
                VectorSubtract(midxyz, ctrl[i][j].xyz, midxyz);
                VectorSubtract(ctrl[i][j+2].xyz, ctrl[i][j].xyz, dir);
                VectorNormalize(dir);
                d = DotProduct(midxyz, dir);
                VectorScale(dir, d, projected);
                VectorSubtract(midxyz, projected, midxyz2);
                len = VectorLengthSquared(midxyz2);
                if (len > maxLen) maxLen = len;
            }
            maxLen = sqrtf(maxLen);
            if (maxLen < 0.1f) { errorTable[n][j+1] = 999; continue; }
            if (width + 2 > BSP_MAX_GRID_SIZE) { errorTable[n][j+1] = 1.0f/maxLen; continue; }
            if (maxLen <= subdivisionsValue) { errorTable[n][j+1] = 1.0f/maxLen; continue; }
            errorTable[n][j+2] = 1.0f/maxLen;
            width += 2;
            for (i = 0; i < height; i++) {
                BspLerpDrawVert(&ctrl[i][j],   &ctrl[i][j+1], &prev);
                BspLerpDrawVert(&ctrl[i][j+1], &ctrl[i][j+2], &next);
                BspLerpDrawVert(&prev, &next, &mid);
                for (k = width - 1; k > j + 3; k--) ctrl[i][k] = ctrl[i][k-2];
                ctrl[i][j+1] = prev;
                ctrl[i][j+2] = mid;
                ctrl[i][j+3] = next;
            }
            j -= 2;
        }
        BspTranspose(width, height, ctrl);
        t = width; width = height; height = t;
    }

    BspPutPointsOnCurve(ctrl, width, height);

    for (i = 1; i < width-1; i++) {
        if (errorTable[0][i] != 999) continue;
        for (j = i+1; j < width; j++) {
            for (k = 0; k < height; k++) ctrl[k][j-1] = ctrl[k][j];
            errorTable[0][j-1] = errorTable[0][j];
        }
        width--;
    }
    for (i = 1; i < height-1; i++) {
        if (errorTable[1][i] != 999) continue;
        for (j = i+1; j < height; j++) {
            for (k = 0; k < width; k++) ctrl[j-1][k] = ctrl[j][k];
            errorTable[1][j-1] = errorTable[1][j];
        }
        height--;
    }
    if (height > width) {
        BspTranspose(width, height, ctrl);
        BspInvertErrorTable(errorTable, width, height);
        t = width; width = height; height = t;
        BspInvertCtrl(width, height, ctrl);
    }
    BspMakeMeshNormals(width, height, ctrl);
    return BspCreateSurfaceGridMesh(width, height, ctrl, errorTable);
}

/* ---- tr_bsp.c Parse* ports ---- */

static void BspParseFace(const dsurface_t *ds, const drawVert_t *verts, int numPoints,
                         bspMsurface_t *surf, const int *srcIndexes, int numIndexes,
                         bspShader_t *shaderTab, int numShaders) {
    int i, j, sfaceSize, ofsIndexes;
    bspSrfSurfaceFace_t *cv;
    int *indexes;
    int shaderNum = LittleLong(ds->shaderNum);

    if (shaderNum >= 0 && shaderNum < numShaders)
        surf->shader = &shaderTab[shaderNum];
    else
        surf->shader = &shaderTab[0];

    if (numPoints > BSP_MAX_FACE_POINTS) numPoints = BSP_MAX_FACE_POINTS;

    sfaceSize = sizeof(*cv) - sizeof(cv->points) + sizeof(cv->points[0]) * numPoints;
    ofsIndexes = sfaceSize;
    sfaceSize += sizeof(int) * numIndexes;

    cv = (bspSrfSurfaceFace_t *)BspBlobAlloc(sfaceSize);
    if (!cv) return;
    cv->surfaceType = BSP_SF_FACE;
    cv->numPoints = numPoints;
    cv->numIndices = numIndexes;
    cv->ofsIndices = ofsIndexes;

    ClearBounds(surf->bounds[0], surf->bounds[1]);
    for (i = 0; i < numPoints; i++) {
        for (j = 0; j < 3; j++)
            cv->points[i][j] = LittleFloat(verts[i].xyz[j]);
        AddPointToBounds(cv->points[i], surf->bounds[0], surf->bounds[1]);
        for (j = 0; j < 2; j++) {
            cv->points[i][3+j] = LittleFloat(verts[i].st[j]);
            cv->points[i][5+j] = LittleFloat(verts[i].lightmap[j]);
        }
        Com_Memcpy((byte *)&cv->points[i][7], verts[i].color.rgba, 4);
    }
    surf->boundsValid = (numPoints > 0) ? qtrue : qfalse;

    indexes = (int *)((byte *)cv + cv->ofsIndices);
    for (i = 0; i < numIndexes; i++) {
        unsigned num = LittleLong(srcIndexes[i]);
        if ((int)num >= numPoints) num = 0;
        indexes[i] = (int)num;
    }

    for (i = 0; i < 3; i++)
        cv->plane.normal[i] = LittleFloat(ds->lightmapVecs[2][i]);
    for (i = 0; i < 3; i++)
        cv->plane.normal[i] = BspClampDenorm(cv->plane.normal[i]);

    cv->plane.dist = DotProduct(cv->points[0], cv->plane.normal);
    SetPlaneSignbits(&cv->plane);
    cv->plane.type = PlaneTypeForNormal(cv->plane.normal);

    surf->data = (bspSurfaceType_t *)cv;
}

static void BspParseMesh(const dsurface_t *ds, const drawVert_t *verts, int numVerts,
                         bspMsurface_t *surf,
                         bspShader_t *shaderTab, int numShaders) {
    int i, j;
    unsigned width, height, numPoints;
    drawVert_t points[BSP_MAX_PATCH_SIZE * BSP_MAX_PATCH_SIZE];
    vec3_t bounds[2], tmpVec;
    int shaderNum = LittleLong(ds->shaderNum);
    bspSrfGridMesh_t *grid;
    static bspSurfaceType_t skipData = BSP_SF_SKIP;

    if (shaderNum >= 0 && shaderNum < numShaders)
        surf->shader = &shaderTab[shaderNum];
    else
        surf->shader = &shaderTab[0];

    width = (unsigned)LittleLong(ds->patchWidth);
    height = (unsigned)LittleLong(ds->patchHeight);
    if (width <= 2 || height <= 2 || !(width & 1) || !(height & 1) ||
        width > BSP_MAX_PATCH_SIZE || height > BSP_MAX_PATCH_SIZE ||
        width * height > ARRAY_LEN(points)) {
        surf->data = &skipData;
        return;
    }
    numPoints = width * height;
    if (numPoints > (unsigned)numVerts) {
        surf->data = &skipData;
        return;
    }
    for (i = 0; i < (int)numPoints; i++) {
        for (j = 0; j < 3; j++) {
            points[i].xyz[j] = LittleFloat(verts[i].xyz[j]);
            points[i].normal[j] = BspClampDenorm(LittleFloat(verts[i].normal[j]));
        }
        for (j = 0; j < 2; j++) {
            points[i].st[j] = LittleFloat(verts[i].st[j]);
            points[i].lightmap[j] = LittleFloat(verts[i].lightmap[j]);
        }
        Com_Memcpy(points[i].color.rgba, verts[i].color.rgba, 4);
    }

    grid = BspSubdividePatchToGrid((int)width, (int)height, points);
    if (!grid) {
        surf->data = &skipData;
        return;
    }
    surf->data = (bspSurfaceType_t *)grid;
    VectorCopy(grid->meshBounds[0], surf->bounds[0]);
    VectorCopy(grid->meshBounds[1], surf->bounds[1]);
    surf->boundsValid = qtrue;

    for (i = 0; i < 3; i++) {
        bounds[0][i] = LittleFloat(ds->lightmapVecs[0][i]);
        bounds[1][i] = LittleFloat(ds->lightmapVecs[1][i]);
    }
    VectorAdd(bounds[0], bounds[1], bounds[1]);
    VectorScale(bounds[1], 0.5f, grid->lodOrigin);
    VectorSubtract(bounds[0], grid->lodOrigin, tmpVec);
    grid->lodRadius = VectorLength(tmpVec);
}

static void BspParseTriSurf(const dsurface_t *ds, const drawVert_t *verts, int numVerts,
                            bspMsurface_t *surf, const int *srcIndexes, int numIndexes,
                            bspShader_t *shaderTab, int numShaders) {
    int i, j;
    bspSrfTriangles_t *tri;
    int shaderNum = LittleLong(ds->shaderNum);

    if (shaderNum >= 0 && shaderNum < numShaders)
        surf->shader = &shaderTab[shaderNum];
    else
        surf->shader = &shaderTab[0];

    tri = (bspSrfTriangles_t *)BspBlobAlloc(sizeof(*tri) + numVerts * sizeof(tri->verts[0])
                                          + numIndexes * sizeof(tri->indexes[0]));
    if (!tri) return;
    tri->surfaceType = BSP_SF_TRIANGLES;
    tri->numVerts = numVerts;
    tri->numIndexes = numIndexes;
    tri->verts = (drawVert_t *)(tri + 1);
    tri->indexes = (int *)(tri->verts + tri->numVerts);

    surf->data = (bspSurfaceType_t *)tri;

    ClearBounds(tri->bounds[0], tri->bounds[1]);
    for (i = 0; i < numVerts; i++) {
        for (j = 0; j < 3; j++) {
            tri->verts[i].xyz[j] = LittleFloat(verts[i].xyz[j]);
            tri->verts[i].normal[j] = BspClampDenorm(LittleFloat(verts[i].normal[j]));
        }
        AddPointToBounds(tri->verts[i].xyz, tri->bounds[0], tri->bounds[1]);
        for (j = 0; j < 2; j++) {
            tri->verts[i].st[j] = LittleFloat(verts[i].st[j]);
            tri->verts[i].lightmap[j] = LittleFloat(verts[i].lightmap[j]);
        }
        Com_Memcpy(tri->verts[i].color.rgba, verts[i].color.rgba, 4);
    }
    for (i = 0; i < numIndexes; i++) {
        int v = (int)LittleLong(srcIndexes[i]);
        if (v < 0 || v >= numVerts) v = 0;
        tri->indexes[i] = v;
    }
    VectorCopy(tri->bounds[0], surf->bounds[0]);
    VectorCopy(tri->bounds[1], surf->bounds[1]);
    surf->boundsValid = (numVerts > 0) ? qtrue : qfalse;
}

static void BspParseFlare(const dsurface_t *ds, bspMsurface_t *surf,
                          bspShader_t *shaderTab, int numShaders) {
    int i;
    bspSrfFlare_t *flare;
    int shaderNum = LittleLong(ds->shaderNum);

    if (shaderNum >= 0 && shaderNum < numShaders)
        surf->shader = &shaderTab[shaderNum];
    else
        surf->shader = &shaderTab[0];

    flare = (bspSrfFlare_t *)BspBlobAlloc(sizeof(*flare));
    if (!flare) return;
    flare->surfaceType = BSP_SF_FLARE;
    surf->data = (bspSurfaceType_t *)flare;
    for (i = 0; i < 3; i++) {
        flare->origin[i] = LittleFloat(ds->lightmapOrigin[i]);
        flare->color[i]  = LittleFloat(ds->lightmapVecs[0][i]);
        flare->normal[i] = BspClampDenorm(LittleFloat(ds->lightmapVecs[2][i]));
    }
    for (i = 0; i < 3; i++) {
        surf->bounds[0][i] = flare->origin[i] - 16.0f;
        surf->bounds[1][i] = flare->origin[i] + 16.0f;
    }
    surf->boundsValid = qtrue;
}

/* ---- tr_bsp.c Load*() ports ---- */

static void BspLoadShaders(const dheader_t *header, const byte *fileBase,
                           int *outNumFaces, int *outNumMeshes, int *outNumTris, int *outNumFlares) {
    const dshader_t *in;
    int i, count;
    bspShader_t *out;

    in = (const dshader_t *)(fileBase + LittleLong(header->lumps[LUMP_SHADERS].fileofs));
    count = LittleLong(header->lumps[LUMP_SHADERS].filelen) / (int)sizeof(*in);
    out = (bspShader_t *)ri.Malloc(count * sizeof(*out));
    s_bspWorld.shaders = out;
    s_bspWorld.numShaders = count;
    for (i = 0; i < count; i++) {
        out[i].surfaceFlags = LittleLong(in[i].surfaceFlags);
        out[i].contentFlags = LittleLong(in[i].contentFlags);
    }
    (void)outNumFaces; (void)outNumMeshes; (void)outNumTris; (void)outNumFlares;
}

static void BspLoadPlanes(const dheader_t *header, const byte *fileBase) {
    const dplane_t *in;
    cplane_t *out;
    int i, j, count, bits;

    in = (const dplane_t *)(fileBase + LittleLong(header->lumps[LUMP_PLANES].fileofs));
    count = LittleLong(header->lumps[LUMP_PLANES].filelen) / (int)sizeof(*in);
    out = (cplane_t *)ri.Malloc(count * 2 * sizeof(*out));
    Com_Memset(out, 0, count * 2 * sizeof(*out));
    s_bspWorld.planes = out;
    s_bspWorld.numplanes = count;
    for (i = 0; i < count; i++, in++, out++) {
        bits = 0;
        for (j = 0; j < 3; j++) {
            out->normal[j] = LittleFloat(in->normal[j]);
            if (out->normal[j] < 0) bits |= 1 << j;
        }
        out->dist = LittleFloat(in->dist);
        out->type = PlaneTypeForNormal(out->normal);
        out->signbits = bits;
    }
}

static void BspLoadMarksurfaces(const dheader_t *header, const byte *fileBase) {
    const int *in;
    int i, count;
    bspMsurface_t **out;

    in = (const int *)(fileBase + LittleLong(header->lumps[LUMP_LEAFSURFACES].fileofs));
    count = LittleLong(header->lumps[LUMP_LEAFSURFACES].filelen) / (int)sizeof(*in);
    out = (bspMsurface_t **)ri.Malloc(count * sizeof(*out));
    s_bspWorld.marksurfaces = out;
    s_bspWorld.nummarksurfaces = count;
    for (i = 0; i < count; i++) {
        int idx = (int)LittleLong(in[i]);
        if (idx < 0 || idx >= s_bspWorld.numsurfaces) idx = 0;
        out[i] = &s_bspWorld.surfaces[idx];
    }
}

static void BspSetParent_r(bspMnode_t *node, bspMnode_t *parent) {
    node->parent = parent;
    if (node->contents != CONTENTS_NODE) return;
    BspSetParent_r(node->children[0], node);
    BspSetParent_r(node->children[1], node);
}

static void BspLoadNodesAndLeafs(const dheader_t *header, const byte *fileBase) {
    const dnode_t *in;
    const dleaf_t *inLeaf;
    bspMnode_t *out;
    int i, j, numNodes, numLeafs;
    unsigned p, firstmarksurface, nummarksurfaces;

    in = (const dnode_t *)(fileBase + LittleLong(header->lumps[LUMP_NODES].fileofs));
    numNodes = LittleLong(header->lumps[LUMP_NODES].filelen) / (int)sizeof(dnode_t);
    numLeafs = LittleLong(header->lumps[LUMP_LEAFS].filelen) / (int)sizeof(dleaf_t);

    out = (bspMnode_t *)ri.Malloc((numNodes + numLeafs) * sizeof(*out));
    Com_Memset(out, 0, (numNodes + numLeafs) * sizeof(*out));
    s_bspWorld.nodes = out;
    s_bspWorld.numnodes = numNodes + numLeafs;
    s_bspWorld.numDecisionNodes = numNodes;

    for (i = 0; i < numNodes; i++, in++, out++) {
        for (j = 0; j < 3; j++) {
            out->mins[j] = (float)LittleLong(in->mins[j]);
            out->maxs[j] = (float)LittleLong(in->maxs[j]);
        }
        p = (unsigned)LittleLong(in->planeNum);
        if ((int)p >= s_bspWorld.numplanes) p = 0;
        out->plane = s_bspWorld.planes + p;
        out->contents = CONTENTS_NODE;
        for (j = 0; j < 2; j++) {
            p = (unsigned)LittleLong(in->children[j]);
            if (p & 0x80000000u) {
                p = ~p;
                if ((int)p >= numLeafs) p = 0;
                out->children[j] = s_bspWorld.nodes + numNodes + p;
            } else {
                if ((int)p >= numNodes) p = 0;
                out->children[j] = s_bspWorld.nodes + p;
            }
        }
    }

    inLeaf = (const dleaf_t *)(fileBase + LittleLong(header->lumps[LUMP_LEAFS].fileofs));
    for (i = 0; i < numLeafs; i++, inLeaf++, out++) {
        for (j = 0; j < 3; j++) {
            out->mins[j] = (float)LittleLong(inLeaf->mins[j]);
            out->maxs[j] = (float)LittleLong(inLeaf->maxs[j]);
        }
        out->cluster = LittleLong(inLeaf->cluster);
        out->area    = LittleLong(inLeaf->area);
        if (out->cluster >= s_bspWorld.numClusters) {
            s_bspWorld.numClusters = out->cluster + 1;
        }
        out->contents = 0; /* !=CONTENTS_NODE — it's a leaf */
        firstmarksurface = (unsigned)LittleLong(inLeaf->firstLeafSurface);
        nummarksurfaces  = (unsigned)LittleLong(inLeaf->numLeafSurfaces);
        if ((int)(firstmarksurface + nummarksurfaces) > s_bspWorld.nummarksurfaces) {
            firstmarksurface = 0;
            nummarksurfaces = 0;
        }
        out->firstmarksurface = s_bspWorld.marksurfaces + firstmarksurface;
        out->nummarksurfaces = (int)nummarksurfaces;
    }

    BspSetParent_r(s_bspWorld.nodes, NULL);
}

static void BspLoadSurfaces(const dheader_t *header, const byte *fileBase,
                            const dsurface_t *surfIn, int surfaceCount,
                            const drawVert_t *dv, int totalVerts,
                            const int *indexes, int totalIndexes,
                            int *outFaces, int *outMeshes, int *outTris, int *outFlares) {
    int i;
    int numFaces = 0, numMeshes = 0, numTris = 0, numFlares = 0;
    bspMsurface_t *out;
    unsigned firstVert = 0, numVerts = 0, firstIndex = 0, numIndexes = 0;

    (void)header;
    out = (bspMsurface_t *)ri.Malloc(surfaceCount * sizeof(*out));
    Com_Memset(out, 0, surfaceCount * sizeof(*out));
    s_bspWorld.surfaces = out;
    s_bspWorld.numsurfaces = surfaceCount;

    for (i = 0; i < surfaceCount; i++, surfIn++, out++) {
        unsigned type = (unsigned)LittleLong(surfIn->surfaceType);
        if (type != MST_FLARE) {
            firstVert = (unsigned)LittleLong(surfIn->firstVert);
            if (type == MST_PATCH) numVerts = 0;
            else numVerts = (unsigned)LittleLong(surfIn->numVerts);
            if ((int)(firstVert + numVerts) > totalVerts) { firstVert = 0; numVerts = 0; }
            if (type != MST_PATCH) {
                firstIndex = (unsigned)LittleLong(surfIn->firstIndex);
                numIndexes = (unsigned)LittleLong(surfIn->numIndexes);
                if ((int)(firstIndex + numIndexes) > totalIndexes) { firstIndex = 0; numIndexes = 0; }
                if (numIndexes % 3) numIndexes -= numIndexes % 3;
            }
        }
        out->fogIndex = LittleLong(surfIn->fogNum) + 1;
        switch (type) {
            case MST_PATCH:
                BspParseMesh(surfIn, dv + firstVert, totalVerts - (int)firstVert,
                             out, s_bspWorld.shaders, s_bspWorld.numShaders);
                numMeshes++;
                break;
            case MST_TRIANGLE_SOUP:
                BspParseTriSurf(surfIn, dv + firstVert, (int)numVerts, out,
                                indexes + firstIndex, (int)numIndexes,
                                s_bspWorld.shaders, s_bspWorld.numShaders);
                numTris++;
                break;
            case MST_PLANAR:
                BspParseFace(surfIn, dv + firstVert, (int)numVerts, out,
                             indexes + firstIndex, (int)numIndexes,
                             s_bspWorld.shaders, s_bspWorld.numShaders);
                numFaces++;
                break;
            case MST_FLARE:
                BspParseFlare(surfIn, out, s_bspWorld.shaders, s_bspWorld.numShaders);
                numFlares++;
                break;
            default:
                break;
        }
    }
    *outFaces  = numFaces;
    *outMeshes = numMeshes;
    *outTris   = numTris;
    *outFlares = numFlares;
}

static void BspFreeWorld(void) {
    if (s_bspWorld.shaders)      ri.Free(s_bspWorld.shaders);
    if (s_bspWorld.planes)       ri.Free(s_bspWorld.planes);
    if (s_bspWorld.nodes)        ri.Free(s_bspWorld.nodes);
    if (s_bspWorld.surfaces)     ri.Free(s_bspWorld.surfaces);
    if (s_bspWorld.marksurfaces) ri.Free(s_bspWorld.marksurfaces);
    if (s_bspWorld.blobPool)     ri.Free(s_bspWorld.blobPool);
    Com_Memset(&s_bspWorld, 0, sizeof(s_bspWorld));
}

static qboolean BspLoad(const dheader_t *header, const byte *fileBase,
                        const dsurface_t *surfIn, int surfaceCount,
                        const drawVert_t *dv, int totalVerts,
                        const int *indexes, int totalIndexes) {
    int numFaces = 0, numMeshes = 0, numTris = 0, numFlares = 0;
    size_t blobBudget;

    BspFreeWorld();

    /* Blob pool budget: sized against total BSP geometry + fat-patch overhead.
     * Faces store (points + indices) inline; the totalVerts/totalIndexes
     * terms cover them. Tri-surfs inline drawVert_t + int[] — also covered
     * by totalVerts. Patches are the ONLY surface kind that blows up after
     * subdivision, worst-case roughly 65×65 drawVerts per patch. So the
     * fat-patch term must multiply by patchCount, NOT surfaceCount —
     * otherwise complex maps (nv15 has ~29k surfaces but maybe <500 are
     * patches) over-allocate by ~60× and trip Z_TagMalloc's INT_MAX guard
     * with a 5.3GB request. Count patches in a quick first pass. */
    {
        int patchCount = 0;
        for (int s = 0; s < surfaceCount; s++) {
            if (LittleLong(surfIn[s].surfaceType) == MST_PATCH) {
                patchCount++;
            }
        }
        blobBudget = (size_t)totalVerts * (sizeof(drawVert_t) + 32)
                   + (size_t)totalIndexes * sizeof(int) * 2
                   + (size_t)patchCount * (sizeof(bspSrfGridMesh_t) + BSP_MAX_GRID_SIZE * BSP_MAX_GRID_SIZE * sizeof(drawVert_t))
                   + 1024 * 1024;
        ri.Printf(PRINT_DEVELOPER, "[BSP] blobBudget surfaces=%d patches=%d → %zu bytes\n",
                  surfaceCount, patchCount, blobBudget);
    }
    s_bspWorld.blobPool = (byte *)ri.Malloc(blobBudget);
    s_bspWorld.blobCap  = blobBudget;
    s_bspWorld.blobUsed = 0;
    Com_Memset(s_bspWorld.blobPool, 0, blobBudget);

    if (r_marksOnTriangleMeshes == NULL)
        r_marksOnTriangleMeshes = ri.Cvar_Get("r_marksOnTriangleMeshes", "0", CVAR_ARCHIVE);
    if (r_subdivisions_bsp == NULL)
        r_subdivisions_bsp = ri.Cvar_Get("r_subdivisions", "1", CVAR_ARCHIVE_ND | CVAR_LATCH);

    BspLoadShaders(header, fileBase, &numFaces, &numMeshes, &numTris, &numFlares);
    BspLoadPlanes(header, fileBase);
    BspLoadSurfaces(header, fileBase, surfIn, surfaceCount,
                    dv, totalVerts, indexes, totalIndexes,
                    &numFaces, &numMeshes, &numTris, &numFlares);
    BspLoadMarksurfaces(header, fileBase);
    BspLoadNodesAndLeafs(header, fileBase);

    s_bspWorld.loaded = qtrue;

    /* Validation milestone logs — matches user-specified checklist */
    ri.Printf(PRINT_ALL, "[BSP] nodes=%d leafs=%d planes=%d\n",
              s_bspWorld.numDecisionNodes,
              s_bspWorld.numnodes - s_bspWorld.numDecisionNodes,
              s_bspWorld.numplanes);
    ri.Printf(PRINT_ALL, "[BSP] leafsurfaces=%d\n", s_bspWorld.nummarksurfaces);
    ri.Printf(PRINT_ALL, "[SURF] faces=%d grids=%d tris=%d flares=%d\n",
              numFaces, numMeshes, numTris, numFlares);
    ri.Printf(PRINT_ALL, "[BSP] blobUsed=%zu/%zu bytes\n",
              s_bspWorld.blobUsed, s_bspWorld.blobCap);
    return qtrue;
}

/* ========================================================================== */

static void MetalWorldSetSurfaceDrawRange(int surfaceIndex, uint32_t firstDraw, uint32_t endDraw) {
    if (s_world.surfaceDrawRanges == NULL) return;
    if (surfaceIndex < 0 || surfaceIndex >= s_world.surfaceDrawRangeCount) return;
    if (endDraw < firstDraw) endDraw = firstDraw;
    s_world.surfaceDrawRanges[surfaceIndex].firstDraw = firstDraw;
    s_world.surfaceDrawRanges[surfaceIndex].drawCount = endDraw - firstDraw;
}

static bspMnode_t *MetalWorldPointInLeaf(const vec3_t p) {
    bspMnode_t *node;
    if (!s_bspWorld.loaded || s_bspWorld.nodes == NULL) {
        return NULL;
    }
    node = s_bspWorld.nodes;
    while (node != NULL && node->contents == CONTENTS_NODE) {
        const cplane_t *plane = node->plane;
        float d;
        if (plane == NULL) {
            return NULL;
        }
        d = DotProduct(p, plane->normal) - plane->dist;
        node = node->children[(d > 0.0f) ? 0 : 1];
    }
    return node;
}

static const byte *MetalWorldClusterPVS(int cluster) {
    if (cluster < 0 || cluster >= s_bspWorld.numClusters) {
        return NULL;
    }
    if (ri.CM_ClusterPVS != NULL) {
        return ri.CM_ClusterPVS(cluster);
    }
    return NULL;
}

static uint32_t MetalWorldAreaMaskHash(const byte *areamask) {
    uint32_t hash = 2166136261u;
    int i;
    if (areamask == NULL) {
        return 0;
    }
    for (i = 0; i < MAX_MAP_AREA_BYTES; ++i) {
        hash ^= (uint32_t)areamask[i];
        hash *= 16777619u;
    }
    return (hash != 0) ? hash : 1u;
}

static void MetalWorldBumpVisCount(void) {
    s_world.visibleVisCount += 1;
    if (s_world.visibleVisCount == 0) {
        int i;
        for (i = 0; i < s_bspWorld.numnodes; ++i) {
            s_bspWorld.nodes[i].visframe = 0;
        }
        s_world.visibleVisCount = 1;
    }
}

static uint32_t MetalWorldNextSurfaceStamp(void) {
    s_world.visibleSurfaceStamp += 1;
    if (s_world.visibleSurfaceStamp == 0) {
        int i;
        if (s_bspWorld.surfaces != NULL) {
            for (i = 0; i < s_bspWorld.numsurfaces; ++i) {
                s_bspWorld.surfaces[i].metalVisibleStamp = 0;
            }
        }
        s_world.visibleSurfaceStamp = 1;
    }
    return s_world.visibleSurfaceStamp;
}

static uint32_t MetalWorldNextProbeDrawStamp(void) {
    s_world.probeDrawStamp += 1;
    if (s_world.probeDrawStamp == 0) {
        if (s_world.probeDrawStamps != NULL && s_world.probeDrawCapacity > 0) {
            Com_Memset(s_world.probeDrawStamps, 0,
                       s_world.probeDrawCapacity * sizeof(s_world.probeDrawStamps[0]));
        }
        s_world.probeDrawStamp = 1;
    }
    return s_world.probeDrawStamp;
}

static void MetalWorldMarkAllLeaves(void) {
    int i;
    MetalWorldBumpVisCount();
    for (i = 0; i < s_bspWorld.numnodes; ++i) {
        s_bspWorld.nodes[i].visframe = (int)s_world.visibleVisCount;
    }
}

static void MetalWorldMarkLeaves(const vec3_t vieworg, const byte *areamask) {
    bspMnode_t *leaf;
    const byte *vis;
    int cluster;
    uint32_t areaMaskHash;
    int i;

    if (!s_bspWorld.loaded || s_bspWorld.nodes == NULL || s_bspWorld.numnodes <= 0) {
        return;
    }

    leaf = MetalWorldPointInLeaf(vieworg);
    if (leaf == NULL) {
        MetalWorldMarkAllLeaves();
        s_world.lastViewCluster = -2;
        return;
    }

    cluster = leaf->cluster;
    areaMaskHash = MetalWorldAreaMaskHash(areamask);
    if (cluster == s_world.lastViewCluster &&
        s_world.visibleVisCount != 0 &&
        s_world.lastAreaMaskValid &&
        s_world.lastAreaMaskHash == areaMaskHash) {
        return;
    }

    vis = MetalWorldClusterPVS(cluster);
    if (cluster < 0 || vis == NULL || s_bspWorld.numClusters <= 0) {
        MetalWorldMarkAllLeaves();
        s_world.lastViewCluster = cluster;
        s_world.lastAreaMaskHash = areaMaskHash;
        s_world.lastAreaMaskValid = qtrue;
        return;
    }

    MetalWorldBumpVisCount();
    s_world.lastViewCluster = cluster;
    s_world.lastAreaMaskHash = areaMaskHash;
    s_world.lastAreaMaskValid = qtrue;

    for (i = s_bspWorld.numDecisionNodes; i < s_bspWorld.numnodes; ++i) {
        bspMnode_t *node = &s_bspWorld.nodes[i];
        int leafCluster = node->cluster;
        bspMnode_t *parent;
        if (leafCluster < 0 || leafCluster >= s_bspWorld.numClusters) {
            continue;
        }
        if (areamask != NULL && node->area >= 0 &&
            (areamask[node->area >> 3] & (1 << (node->area & 7))) != 0) {
            continue;
        }
        if ((vis[leafCluster >> 3] & (1 << (leafCluster & 7))) == 0) {
            continue;
        }
        for (parent = node; parent != NULL; parent = parent->parent) {
            if (parent->visframe == (int)s_world.visibleVisCount) {
                break;
            }
            parent->visframe = (int)s_world.visibleVisCount;
        }
    }
}

static void MetalWorldBuildFrustum(cplane_t frustum[4],
                                   const vec3_t vieworg,
                                   const vec3_t axis0,
                                   const vec3_t axis1,
                                   const vec3_t axis2,
                                   float fovX,
                                   float fovY) {
    float xmax = tanf(DEG2RAD(fovX) * 0.5f);
    float ymax = tanf(DEG2RAD(fovY) * 0.5f);
    float length;
    float oppleg;
    float adjleg;
    int i;

    if (xmax < 0.001f) xmax = 0.001f;
    if (ymax < 0.001f) ymax = 0.001f;

    length = sqrtf(xmax * xmax + 1.0f);
    oppleg = xmax / length;
    adjleg = 1.0f / length;

    VectorScale(axis0, oppleg, frustum[0].normal);
    VectorMA(frustum[0].normal, adjleg, axis1, frustum[0].normal);

    VectorScale(axis0, oppleg, frustum[1].normal);
    VectorMA(frustum[1].normal, -adjleg, axis1, frustum[1].normal);

    length = sqrtf(ymax * ymax + 1.0f);
    oppleg = ymax / length;
    adjleg = 1.0f / length;

    VectorScale(axis0, oppleg, frustum[2].normal);
    VectorMA(frustum[2].normal, adjleg, axis2, frustum[2].normal);

    VectorScale(axis0, oppleg, frustum[3].normal);
    VectorMA(frustum[3].normal, -adjleg, axis2, frustum[3].normal);

    for (i = 0; i < 4; ++i) {
        frustum[i].type = PLANE_NON_AXIAL;
        frustum[i].dist = DotProduct(vieworg, frustum[i].normal);
        SetPlaneSignbits(&frustum[i]);
    }
}

static qboolean MetalWorldSurfaceBoundsInFrustum(bspMsurface_t *surf,
                                                 const cplane_t frustum[4]) {
    int i;
    if (surf == NULL || !surf->boundsValid) {
        return qtrue;
    }
    for (i = 0; i < 4; ++i) {
        if (BoxOnPlaneSide(surf->bounds[0], surf->bounds[1], (cplane_t *)&frustum[i]) == 2) {
            return qfalse;
        }
    }
    return qtrue;
}

static qboolean MetalWorldCullFaceSurface(bspMsurface_t *surf,
                                          Q3MetalSurfaceDrawRange range,
                                          const vec3_t vieworg) {
    bspSrfSurfaceFace_t *face;
    Q3MetalWorldDrawCmd *draw;
    uint32_t cullMode;
    float d;

    if (surf == NULL || surf->data == NULL || *(surf->data) != BSP_SF_FACE) {
        return qfalse;
    }
    if (range.drawCount == 0 || range.firstDraw >= s_world.drawCount) {
        return qfalse;
    }
    draw = &s_world.draws[range.firstDraw];
    if (draw->stageCount == 0) {
        return qfalse;
    }

    cullMode = draw->stages[0].cullMode;
    if (cullMode == METAL_SHADER_CULL_DISABLE) {
        return qfalse;
    }

    face = (bspSrfSurfaceFace_t *)surf->data;
    d = DotProduct(vieworg, face->plane.normal);
    if (cullMode == METAL_SHADER_CULL_FRONT) {
        return (d > face->plane.dist + 8.0f) ? qtrue : qfalse;
    }
    return (d < face->plane.dist - 8.0f) ? qtrue : qfalse;
}

static void MetalWorldAppendSurfaceDraws(bspMsurface_t *surf,
                                         uint32_t surfaceStamp,
                                         const vec3_t vieworg,
                                         const cplane_t frustum[4]) {
    intptr_t surfaceIndex;
    Q3MetalSurfaceDrawRange range;

    if (surf == NULL || s_bspWorld.surfaces == NULL) return;
    if (surf->metalVisibleStamp == surfaceStamp) return;
    if (!MetalWorldSurfaceBoundsInFrustum(surf, frustum)) return;

    surfaceIndex = surf - s_bspWorld.surfaces;
    if (surfaceIndex < 0 || surfaceIndex >= s_world.surfaceDrawRangeCount) return;
    if (s_world.surfaceDrawRanges == NULL || s_world.visibleDraws == NULL) return;

    range = s_world.surfaceDrawRanges[surfaceIndex];
    if (range.drawCount == 0) return;
    if (range.firstDraw >= s_world.drawCount) return;
    if (range.firstDraw + range.drawCount > s_world.drawCount) {
        range.drawCount = s_world.drawCount - range.firstDraw;
    }
    if (MetalWorldCullFaceSurface(surf, range, vieworg)) return;

    surf->metalVisibleStamp = surfaceStamp;

    if (range.drawCount > s_world.visibleDrawCapacity - s_world.visibleDrawCount) {
        range.drawCount = s_world.visibleDrawCapacity - s_world.visibleDrawCount;
    }
    if (range.drawCount == 0) return;
    Com_Memcpy(&s_world.visibleDraws[s_world.visibleDrawCount],
               &s_world.draws[range.firstDraw],
               range.drawCount * sizeof(s_world.visibleDraws[0]));
    s_world.visibleDrawCount += range.drawCount;
}

static qboolean MetalWorldVisibleDrawAlreadyHas(const Q3MetalWorldDrawCmd *draw) {
    uint32_t i;

    if (draw == NULL || s_world.visibleDraws == NULL) return qfalse;

    for (i = 0; i < s_world.visibleDrawCount; ++i) {
        const Q3MetalWorldDrawCmd *visible = &s_world.visibleDraws[i];
        if (visible->firstIndex == draw->firstIndex &&
            visible->indexCount == draw->indexCount &&
            visible->flags == draw->flags &&
            visible->fogIndex == draw->fogIndex &&
            visible->lightmapTextureHandle == draw->lightmapTextureHandle) {
            return qtrue;
        }
    }
    return qfalse;
}

static void MetalWorldAppendFogOverlayDraws(void) {
    uint32_t di;

    if (s_world.draws == NULL || s_world.visibleDraws == NULL) return;

    for (di = 0; di < s_world.drawCount; ++di) {
        const Q3MetalWorldDrawCmd *draw = &s_world.draws[di];
        if ((draw->flags & Q3_METAL_WORLD_DRAWFLAG_FOG_OVERLAY) == 0) {
            continue;
        }
        if (MetalWorldVisibleDrawAlreadyHas(draw)) {
            continue;
        }
        if (s_world.visibleDrawCount >= s_world.visibleDrawCapacity) {
            return;
        }
        s_world.visibleDraws[s_world.visibleDrawCount++] = *draw;
    }
}

static qboolean MetalWorldBoundsWithinDistanceSq(const vec3_t mins,
                                                 const vec3_t maxs,
                                                 const vec3_t origin,
                                                 float maxDistanceSq) {
    float distSq;
    float delta;
    int i;

    if (maxDistanceSq <= 0.0f) {
        return qtrue;
    }

    distSq = 0.0f;
    for (i = 0; i < 3; ++i) {
        if (origin[i] < mins[i]) {
            delta = mins[i] - origin[i];
        } else if (origin[i] > maxs[i]) {
            delta = origin[i] - maxs[i];
        } else {
            delta = 0.0f;
        }
        distSq += delta * delta;
        if (distSq > maxDistanceSq) {
            return qfalse;
        }
    }
    return qtrue;
}

static qboolean MetalWorldSurfaceWithinProbeRadius(bspMsurface_t *surf,
                                                   const vec3_t vieworg,
                                                   float maxDistanceSq) {
    if (maxDistanceSq <= 0.0f) {
        return qtrue;
    }
    if (surf == NULL || !surf->boundsValid) {
        return qtrue;
    }
    return MetalWorldBoundsWithinDistanceSq(surf->bounds[0], surf->bounds[1],
                                            vieworg, maxDistanceSq);
}

static void MetalWorldAppendProbeSurfaceDraws(bspMsurface_t *surf,
                                              uint32_t surfaceStamp,
                                              const vec3_t vieworg,
                                              float maxDistanceSq) {
    intptr_t surfaceIndex;
    Q3MetalSurfaceDrawRange range;
    uint32_t drawIndex;
    qboolean surfaceInRadius;

    if (surf == NULL || s_bspWorld.surfaces == NULL) return;
    if (surf->metalVisibleStamp == surfaceStamp) return;

    surfaceIndex = surf - s_bspWorld.surfaces;
    if (surfaceIndex < 0 || surfaceIndex >= s_world.surfaceDrawRangeCount) return;
    if (s_world.surfaceDrawRanges == NULL || s_world.probeDraws == NULL) return;

    range = s_world.surfaceDrawRanges[surfaceIndex];
    if (range.drawCount == 0) return;
    if (range.firstDraw >= s_world.drawCount) return;
    if (range.firstDraw + range.drawCount > s_world.drawCount) {
        range.drawCount = s_world.drawCount - range.firstDraw;
    }
    if (MetalWorldCullFaceSurface(surf, range, vieworg)) return;

    surf->metalVisibleStamp = surfaceStamp;
    surfaceInRadius = MetalWorldSurfaceWithinProbeRadius(surf, vieworg, maxDistanceSq);

    for (drawIndex = 0; drawIndex < range.drawCount; ++drawIndex) {
        uint32_t globalDrawIndex = range.firstDraw + drawIndex;
        const Q3MetalWorldDrawCmd *draw = &s_world.draws[globalDrawIndex];
        if (!surfaceInRadius &&
            (draw->flags & Q3_METAL_WORLD_DRAWFLAG_SKY) == 0) {
            continue;
        }
        if (globalDrawIndex < s_world.probeDrawCapacity &&
            s_world.probeDrawStamps != NULL &&
            s_world.probeDrawStamps[globalDrawIndex] == s_world.probeDrawStamp) {
            continue;
        }
        if ((draw->flags & (Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY | (1u << 6))) != 0) {
            continue;
        }
        if (s_world.probeDrawCount >= s_world.probeDrawCapacity) {
            return;
        }
        if (globalDrawIndex < s_world.probeDrawCapacity &&
            s_world.probeDrawStamps != NULL) {
            s_world.probeDrawStamps[globalDrawIndex] = s_world.probeDrawStamp;
        }
        s_world.probeDraws[s_world.probeDrawCount++] = *draw;
    }
}

static void MetalWorldRecursiveProbeNode(bspMnode_t *node,
                                         const vec3_t vieworg,
                                         uint32_t surfaceStamp,
                                         float maxDistanceSq) {
    if (node == NULL) return;
    if (node->visframe != (int)s_world.visibleVisCount) return;
    if (maxDistanceSq > 0.0f &&
        !MetalWorldBoundsWithinDistanceSq(node->mins, node->maxs,
                                          vieworg, maxDistanceSq)) {
        return;
    }

    if (node->contents != CONTENTS_NODE) {
        bspMsurface_t **mark = node->firstmarksurface;
        int c = node->nummarksurfaces;
        while (c-- > 0 && mark != NULL) {
            MetalWorldAppendProbeSurfaceDraws(*mark, surfaceStamp, vieworg, maxDistanceSq);
            mark++;
        }
        return;
    }

    MetalWorldRecursiveProbeNode(node->children[0], vieworg, surfaceStamp, maxDistanceSq);
    MetalWorldRecursiveProbeNode(node->children[1], vieworg, surfaceStamp, maxDistanceSq);
}

static uint32_t MetalWorldBuildProbeDraws(const vec3_t vieworg,
                                          float maxDistance) {
    uint32_t surfaceStamp;
    uint32_t drawStamp;
    float maxDistanceSq;

    s_world.probeDrawCount = 0;

    if (!s_world.loaded || !s_bspWorld.loaded || s_bspWorld.nodes == NULL ||
        s_world.draws == NULL || s_world.probeDraws == NULL ||
        s_world.probeDrawStamps == NULL ||
        s_world.surfaceDrawRanges == NULL || s_world.probeDrawCapacity == 0) {
        return 0;
    }

    MetalWorldMarkLeaves(vieworg, NULL);
    if (s_world.visibleVisCount == 0) {
        return 0;
    }

    if (maxDistance < 0.0f) maxDistance = 0.0f;
    maxDistanceSq = (maxDistance > 0.0f) ? (maxDistance * maxDistance) : 0.0f;
    surfaceStamp = MetalWorldNextSurfaceStamp();
    drawStamp = MetalWorldNextProbeDrawStamp();
    (void)drawStamp;
    MetalWorldRecursiveProbeNode(s_bspWorld.nodes, vieworg, surfaceStamp, maxDistanceSq);
    return s_world.probeDrawCount;
}

static void MetalWorldRecursiveNode(bspMnode_t *node,
                                    int planeBits,
                                    const cplane_t frustum[4],
                                    const vec3_t vieworg,
                                    uint32_t surfaceStamp) {
    int i;

    if (node == NULL) return;
    if (node->visframe != (int)s_world.visibleVisCount) return;

    for (i = 0; i < 4; ++i) {
        int side;
        int bit = 1 << i;
        if ((planeBits & bit) == 0) continue;
        side = BoxOnPlaneSide(node->mins, node->maxs, (cplane_t *)&frustum[i]);
        if (side == 2) return;
        if (side == 1) planeBits &= ~bit;
    }

    if (node->contents != CONTENTS_NODE) {
        bspMsurface_t **mark = node->firstmarksurface;
        int c = node->nummarksurfaces;
        while (c-- > 0 && mark != NULL) {
            MetalWorldAppendSurfaceDraws(*mark, surfaceStamp, vieworg, frustum);
            mark++;
        }
        return;
    }

    MetalWorldRecursiveNode(node->children[0], planeBits, frustum, vieworg, surfaceStamp);
    MetalWorldRecursiveNode(node->children[1], planeBits, frustum, vieworg, surfaceStamp);
}

static void MetalWorldBuildVisibleDraws(const vec3_t vieworg,
                                        const vec3_t axis0,
                                        const vec3_t axis1,
                                        const vec3_t axis2,
                                        float fovX,
                                        float fovY,
                                        const byte *areamask) {
    cplane_t frustum[4];
    uint32_t surfaceStamp;

    s_world.visibleDrawsValid = qfalse;
    s_world.visibleDrawCount = 0;

    if (!s_world.loaded || !s_bspWorld.loaded || s_bspWorld.nodes == NULL ||
        s_world.draws == NULL || s_world.visibleDraws == NULL ||
        s_world.surfaceDrawRanges == NULL || s_world.visibleDrawCapacity == 0) {
        return;
    }

    MetalWorldMarkLeaves(vieworg, areamask);
    if (s_world.visibleVisCount == 0) {
        return;
    }

    MetalWorldBuildFrustum(frustum, vieworg, axis0, axis1, axis2, fovX, fovY);
    surfaceStamp = MetalWorldNextSurfaceStamp();
    MetalWorldRecursiveNode(s_bspWorld.nodes, 15, frustum, vieworg, surfaceStamp);
    /* Fog-volume overlay surfaces are authored as boundary sheets for the
     * whole volume, not normal wall/floor detail. PVS/frustum surface culling
     * can drop the one q3dm4 fog sheet after the demo camera starts moving,
     * which makes fog flash for a few startup frames and then disappear.
     * Keep explicit fog overlays resident in the visible stream; depth test and
     * one-sided culling in Swift still prevent them from drawing through walls. */
    MetalWorldAppendFogOverlayDraws();

    if (s_world.visibleDrawCount > 0) {
        s_world.visibleDrawsValid = qtrue;
    }
}

static uint32_t MetalWorldCurrentDrawCount(void) {
    return (s_world.visibleDrawsValid) ? s_world.visibleDrawCount : s_world.drawCount;
}

static int MetalWorldBlendClass(uint32_t src, uint32_t dst) {
    if (src == Q3_GL_ONE && dst == Q3_GL_ONE) return 5;
    if (src == Q3_GL_SRC_ALPHA && dst == Q3_GL_ONE) return 1;
    if (src == Q3_GL_SRC_ALPHA && dst == Q3_GL_ONE_MINUS_SRC_ALPHA) return 2;
    if ((src == Q3_GL_DST_COLOR && dst == Q3_GL_ZERO) ||
        (src == Q3_GL_ZERO && dst == Q3_GL_SRC_COLOR)) return 3;
    if (src == Q3_GL_ZERO && dst == Q3_GL_ONE_MINUS_SRC_COLOR) return 4;
    return 0;
}

static uint32_t MetalWorldStageRenderPass(const Q3MetalWorldStage *stage) {
    int blendMode;
    if (stage == NULL) return 0;
    blendMode = MetalWorldBlendClass(stage->srcBlend, stage->dstBlend);
    if (stage->useLightmap != 0) return 1;
    if (blendMode == 5) return 4;
    if (blendMode == 1) return 3;
    if (blendMode == 2) return 2;
    if (blendMode == 3) return 1;
    return 0;
}

static qboolean MetalInlineBrushModelValid(const metalModel_t *model) {
    int idx;
    if (model == NULL || model->inlineModelIndex <= 0) return qfalse;
    idx = model->inlineModelIndex;
    if (s_world.inlineModels == NULL || idx >= s_world.inlineModelCount) return qfalse;
    if (s_world.surfaceDrawRanges == NULL || s_world.draws == NULL) return qfalse;
    return qtrue;
}

static qboolean MetalInlineBrushModelStageEmitsOpaque(const Q3MetalWorldStage *stage,
                                                        uint32_t stageIndex) {
    int blendMode;
    if (stage == NULL) return qfalse;
    if (stage->useLightmap != 0 || stage->textureHandle == 0) return qfalse;

    /* Inline brush models (func_door / plats / movers) are submitted through
     * the entity path, but their stages are authored as world shader stages.
     * Treat the base/filter stage as the solid brush surface and drop overlay
     * FX stages; otherwise surfaceparm-trans/filter doors render as ghosts.
     * q3tourney4 has func_door shaders whose first stage is authored as
     * src-alpha/one-minus-src-alpha; force only that stage-0 base texture
     * opaque rather than letting the entity alpha pipeline make the mover a
     * gold ghost. Later alpha stages remain overlays and are skipped. */
    blendMode = MetalWorldBlendClass(stage->srcBlend, stage->dstBlend);
    return (blendMode == 0 || blendMode == 3 || (blendMode == 2 && stageIndex == 0)) ? qtrue : qfalse;
}

static int MetalWorldDrawRenderableStageCount(const Q3MetalWorldDrawCmd *draw) {
    uint32_t si;
    uint32_t stageCount;
    int count = 0;
    if (draw == NULL) return 0;
    stageCount = draw->stageCount;
    if (stageCount > Q3_METAL_MAX_STAGES) stageCount = Q3_METAL_MAX_STAGES;
    for (si = 0; si < stageCount; ++si) {
        const Q3MetalWorldStage *stage = &draw->stages[si];
        if (!MetalInlineBrushModelStageEmitsOpaque(stage, si)) continue;
        count++;
    }
    return count;
}

static void MetalMeasureInlineBrushModel(const metalModel_t *model,
                                         uint32_t *outVerts,
                                         uint32_t *outIndices,
                                         uint32_t *outDraws) {
    const metalInlineModel_t *im;
    int si;
    if (outVerts != NULL) *outVerts = 0;
    if (outIndices != NULL) *outIndices = 0;
    if (outDraws != NULL) *outDraws = 0;
    if (!MetalInlineBrushModelValid(model)) return;

    im = &s_world.inlineModels[model->inlineModelIndex];
    for (si = 0; si < im->numSurfaces; ++si) {
        int surfaceIndex = im->firstSurface + si;
        Q3MetalSurfaceDrawRange range;
        uint32_t di;
        if (surfaceIndex < 0 || surfaceIndex >= s_world.surfaceDrawRangeCount) continue;
        range = s_world.surfaceDrawRanges[surfaceIndex];
        if (range.firstDraw >= s_world.drawCount) continue;
        if (range.firstDraw + range.drawCount > s_world.drawCount) {
            range.drawCount = s_world.drawCount - range.firstDraw;
        }
        for (di = 0; di < range.drawCount; ++di) {
            const Q3MetalWorldDrawCmd *draw = &s_world.draws[range.firstDraw + di];
            int stageDraws = MetalWorldDrawRenderableStageCount(draw);
            if (stageDraws <= 0 || draw->indexCount == 0) continue;
            if (outVerts != NULL) *outVerts += draw->indexCount;
            if (outIndices != NULL) *outIndices += draw->indexCount;
            if (outDraws != NULL) *outDraws += (uint32_t)stageDraws;
        }
    }
}

static uint32_t EntityFlagsForWorldStage(const Q3MetalWorldStage *stage,
                                         qhandle_t textureHandle,
                                         qboolean forceOpaque) {
    const uint32_t blendFlagMask =
        Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE |
        Q3_METAL_ENTITY_DRAWFLAG_ALPHA |
        Q3_METAL_ENTITY_DRAWFLAG_FILTER |
        Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT |
        Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL;
    uint32_t flags = 0;
    int blendMode;
    if (stage == NULL) return flags;
    if (stage->cullMode == METAL_SHADER_CULL_DISABLE) {
        flags |= Q3_METAL_ENTITY_DRAWFLAG_NOCULL;
    }
    if (!forceOpaque) {
        blendMode = MetalWorldBlendClass(stage->srcBlend, stage->dstBlend);
        if (blendMode == 1) flags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE;
        else if (blendMode == 2) flags |= Q3_METAL_ENTITY_DRAWFLAG_ALPHA;
        else if (blendMode == 3) flags |= Q3_METAL_ENTITY_DRAWFLAG_FILTER;
        else if (blendMode == 4) flags |= Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT;
        else if (blendMode == 5) flags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL;
    }

    if (stage->tcGen == 1) flags |= Q3_METAL_ENTITY_DRAWFLAG_TCGEN_ENV;
    if (stage->wrapClampMode != 0) flags |= Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP;
    if (stage->alphaFunc == 1) flags |= Q3_METAL_ENTITY_DRAWFLAG_ATEST_GT0;

    flags = EntityFlagsForTexture(textureHandle, flags, qfalse);
    if (forceOpaque) {
        flags &= ~blendFlagMask;
    }
    return flags;
}

static void CopyWorldStageTcModsToDrawCmd(uint32_t cursor,
                                          const Q3MetalWorldStage *stage) {
    uint32_t n;
    uint32_t i;
    if (stage == NULL) {
        s_entityDraws[cursor].tcModCount = 0;
        return;
    }
    n = stage->tcModCount;
    if (n > Q3_MAX_TCMODS) n = Q3_MAX_TCMODS;
    s_entityDraws[cursor].tcModCount = n;
    for (i = 0; i < n; ++i) {
        s_entityDraws[cursor].tcMods[i] = stage->tcMods[i];
    }
}

static void MetalTransformInlineBrushPoint(const refEntity_t *ent,
                                           const float in[3],
                                           float out[3]) {
    out[0] = ent->origin[0]
        + ent->axis[0][0] * in[0]
        + ent->axis[1][0] * in[1]
        + ent->axis[2][0] * in[2];
    out[1] = ent->origin[1]
        + ent->axis[0][1] * in[0]
        + ent->axis[1][1] * in[1]
        + ent->axis[2][1] * in[2];
    out[2] = ent->origin[2]
        + ent->axis[0][2] * in[0]
        + ent->axis[1][2] * in[1]
        + ent->axis[2][2] * in[2];
}

static void MetalTransformInlineBrushNormal(const refEntity_t *ent,
                                            const float in[3],
                                            float out[3]) {
    out[0] = ent->axis[0][0] * in[0]
        + ent->axis[1][0] * in[1]
        + ent->axis[2][0] * in[2];
    out[1] = ent->axis[0][1] * in[0]
        + ent->axis[1][1] * in[1]
        + ent->axis[2][1] * in[2];
    out[2] = ent->axis[0][2] * in[0]
        + ent->axis[1][2] * in[1]
        + ent->axis[2][2] * in[2];
    VectorNormalize(out);
}

static void MetalEmitInlineBrushVertex(uint32_t dstIndex,
                                       const Q3MetalWorldVertex *src,
                                       const refEntity_t *ent) {
    float er = 1.0f, eg = 1.0f, eb = 1.0f, ea = 1.0f;
    if (ent->shader.rgba[3] != 0) {
        er = (float)ent->shader.rgba[0] / 255.0f;
        eg = (float)ent->shader.rgba[1] / 255.0f;
        eb = (float)ent->shader.rgba[2] / 255.0f;
        ea = (float)ent->shader.rgba[3] / 255.0f;
    }
    MetalTransformInlineBrushPoint(ent, src->position, s_entityVertices[dstIndex].position);
    s_entityVertices[dstIndex].texCoord[0] = src->texCoord[0];
    s_entityVertices[dstIndex].texCoord[1] = src->texCoord[1];
    s_entityVertices[dstIndex].lightmapTexCoord[0] = src->lightmapTexCoord[0];
    s_entityVertices[dstIndex].lightmapTexCoord[1] = src->lightmapTexCoord[1];
    s_entityVertices[dstIndex].color[0] = src->color[0] * er;
    s_entityVertices[dstIndex].color[1] = src->color[1] * eg;
    s_entityVertices[dstIndex].color[2] = src->color[2] * eb;
    s_entityVertices[dstIndex].color[3] = src->color[3] * ea;
    MetalTransformInlineBrushNormal(ent, src->normal, s_entityVertices[dstIndex].normal);
}

static void MetalEmitInlineBrushModel(const metalSceneEntity_t *sceneEntity,
                                      const metalModel_t *model,
                                      uint32_t *vertexCursor,
                                      uint32_t *indexCursor,
                                      uint32_t *drawCursor) {
    const metalInlineModel_t *im;
    int si;
    if (sceneEntity == NULL || !MetalInlineBrushModelValid(model)) return;
    if (vertexCursor == NULL || indexCursor == NULL || drawCursor == NULL) return;

    im = &s_world.inlineModels[model->inlineModelIndex];
    for (si = 0; si < im->numSurfaces; ++si) {
        int surfaceIndex = im->firstSurface + si;
        Q3MetalSurfaceDrawRange range;
        uint32_t di;
        if (surfaceIndex < 0 || surfaceIndex >= s_world.surfaceDrawRangeCount) continue;
        range = s_world.surfaceDrawRanges[surfaceIndex];
        if (range.firstDraw >= s_world.drawCount) continue;
        if (range.firstDraw + range.drawCount > s_world.drawCount) {
            range.drawCount = s_world.drawCount - range.firstDraw;
        }
        for (di = 0; di < range.drawCount; ++di) {
            const Q3MetalWorldDrawCmd *draw = &s_world.draws[range.firstDraw + di];
            uint32_t firstIndex;
            uint32_t tri;
            uint32_t stageCount;
            uint32_t st;
            if (MetalWorldDrawRenderableStageCount(draw) <= 0 || draw->indexCount == 0) continue;
            firstIndex = *indexCursor;

            for (tri = 0; tri + 2 < draw->indexCount; tri += 3) {
                uint32_t order[3];
                int oi;
                if (sceneEntity->mirrored) {
                    order[0] = 0; order[1] = 2; order[2] = 1;
                } else {
                    order[0] = 0; order[1] = 1; order[2] = 2;
                }
                for (oi = 0; oi < 3; ++oi) {
                    uint32_t srcIndex = s_world.indices[draw->firstIndex + tri + order[oi]];
                    uint32_t dstIndex = *vertexCursor;
                    if (srcIndex >= s_world.vertexCount) continue;
                    MetalEmitInlineBrushVertex(dstIndex, &s_world.vertices[srcIndex], &sceneEntity->entity);
                    s_entityIndices[*indexCursor] = dstIndex;
                    *vertexCursor += 1;
                    *indexCursor += 1;
                }
            }

            stageCount = draw->stageCount;
            if (stageCount > Q3_METAL_MAX_STAGES) stageCount = Q3_METAL_MAX_STAGES;
            for (st = 0; st < stageCount; ++st) {
                const Q3MetalWorldStage *stage = &draw->stages[st];
                qhandle_t stageHandle = (qhandle_t)stage->textureHandle;
                int brushBlendMode;
                if (!MetalInlineBrushModelStageEmitsOpaque(stage, st)) continue;
                brushBlendMode = MetalWorldBlendClass(stage->srcBlend, stage->dstBlend);
                if (brushBlendMode == 2 || brushBlendMode == 3) {
                    const metalTexture_t *tex = FindTextureByHandle(stageHandle);
                    static char s_inlineOpaqueSeen[16][MAX_QPATH];
                    static int s_inlineOpaqueSeenCount = 0;
                    const char *name = (tex != NULL && tex->name[0] != '\0') ? tex->name : "(unknown)";
                    int seen = 0;
                    int oi;
                    for (oi = 0; oi < s_inlineOpaqueSeenCount; ++oi) {
                        if (!Q_stricmp(s_inlineOpaqueSeen[oi], name)) { seen = 1; break; }
                    }
                    if (!seen) {
                        if (s_inlineOpaqueSeenCount < (int)(sizeof(s_inlineOpaqueSeen) / sizeof(s_inlineOpaqueSeen[0]))) {
                            Q_strncpyz(s_inlineOpaqueSeen[s_inlineOpaqueSeenCount++], name, MAX_QPATH);
                        }
                        MetalTelemetryPrintf("metal_bmodel_opaque", PRINT_ALL,
                            "[Q3-BMODEL-OPAQUE] forced inline brush stage opaque name='%s' blend=%s\n",
                            name, (brushBlendMode == 2) ? "alpha" : "filter");
                    }
                }
                s_entityDraws[*drawCursor].firstIndex = firstIndex;
                s_entityDraws[*drawCursor].indexCount = *indexCursor - firstIndex;
                s_entityDraws[*drawCursor].textureHandle = (uint32_t)stageHandle;
                s_entityDraws[*drawCursor].flags = EntityFlagsForWorldStage(stage, stageHandle, qtrue) | Q3_METAL_ENTITY_DRAWFLAG_INLINE_MODEL;
                if (!(sceneEntity->entity.renderfx & (RF_NOSHADOW | RF_FIRST_PERSON | RF_DEPTHHACK))) {
                    s_entityDraws[*drawCursor].flags |= Q3_METAL_ENTITY_DRAWFLAG_SHADOW_CASTER;
                }
                s_entityDraws[*drawCursor].fogIndex = draw->fogIndex;
                EmitMetalEntityStageAuditForHandle(stageHandle, "bmodel");
                SetEntityDrawColor(*drawCursor, &sceneEntity->entity, stageHandle);
                s_entityDraws[*drawCursor].lightmapTextureHandle =
                    draw->lightmapTextureHandle != EnsureWhiteTexture() ? draw->lightmapTextureHandle : 0;
                CopyWorldStageTcModsToDrawCmd(*drawCursor, stage);
                *drawCursor += 1;
            }
        }
    }
}

static qboolean MetalWorldDrawHasLightmapStageC(const Q3MetalWorldDrawCmd *draw) {
    uint32_t i;
    uint32_t count;
    if (draw == NULL) return qfalse;
    count = draw->stageCount;
    if (count > Q3_METAL_MAX_STAGES) count = Q3_METAL_MAX_STAGES;
    for (i = 0; i < count; ++i) {
        if (draw->stages[i].useLightmap != 0) return qtrue;
    }
    return qfalse;
}

static qboolean MetalWorldStagesEqualC(const Q3MetalWorldStage *a,
                                       const Q3MetalWorldStage *b) {
    if (a == NULL || b == NULL) return qfalse;
    return (memcmp(a, b, sizeof(*a)) == 0) ? qtrue : qfalse;
}

static qboolean MetalWorldBatchCompatible(const Q3MetalWorldBatchCmd *batch,
                                          const Q3MetalWorldDrawCmd *draw,
                                          const Q3MetalWorldStage *stage,
                                          uint32_t stageIndex,
                                          uint32_t renderPass) {
    const Q3MetalWorldDrawCmd *baseDraw;
    if (batch == NULL || draw == NULL || stage == NULL) return qfalse;
    if (batch->renderPass != renderPass || batch->stageIndex != stageIndex) return qfalse;

    baseDraw = &batch->draw;
    if (baseDraw->lightmapTextureHandle != draw->lightmapTextureHandle ||
        baseDraw->flags != draw->flags ||
        baseDraw->fogIndex != draw->fogIndex ||
        baseDraw->stageCount != draw->stageCount) {
        return qfalse;
    }
    if (MetalWorldDrawHasLightmapStageC(baseDraw) != MetalWorldDrawHasLightmapStageC(draw)) {
        return qfalse;
    }
    if (stageIndex >= draw->stageCount || stageIndex >= baseDraw->stageCount ||
        stageIndex >= Q3_METAL_MAX_STAGES) {
        return qfalse;
    }
    return MetalWorldStagesEqualC(&baseDraw->stages[stageIndex], stage);
}

static qboolean MetalWorldEnsureBatchCapacity(uint32_t batchCapacity,
                                              uint32_t entryCapacity,
                                              uint32_t indexCapacity) {
    if (batchCapacity > s_world.batchCapacity) {
        Q3MetalWorldBatchCmd *newBatches =
            ri.Malloc(batchCapacity * sizeof(*newBatches));
        if (newBatches == NULL) return qfalse;
        if (s_world.batches != NULL) ri.Free(s_world.batches);
        s_world.batches = newBatches;
        s_world.batchCapacity = batchCapacity;
    }
    if (entryCapacity > s_world.batchEntryCapacity) {
        Q3MetalWorldBatchEntry *newEntries =
            ri.Malloc(entryCapacity * sizeof(*newEntries));
        if (newEntries == NULL) return qfalse;
        if (s_world.batchEntries != NULL) ri.Free(s_world.batchEntries);
        s_world.batchEntries = newEntries;
        s_world.batchEntryCapacity = entryCapacity;
    }
    if (indexCapacity > s_world.batchIndexCapacity) {
        uint32_t *newIndices = ri.Malloc(indexCapacity * sizeof(*newIndices));
        if (newIndices == NULL) return qfalse;
        if (s_world.batchIndices != NULL) ri.Free(s_world.batchIndices);
        s_world.batchIndices = newIndices;
        s_world.batchIndexCapacity = indexCapacity;
    }
    if (batchCapacity > s_world.batchWriteCursorCapacity) {
        uint32_t *newCursors = ri.Malloc(batchCapacity * sizeof(*newCursors));
        if (newCursors == NULL) return qfalse;
        if (s_world.batchWriteCursors != NULL) ri.Free(s_world.batchWriteCursors);
        s_world.batchWriteCursors = newCursors;
        s_world.batchWriteCursorCapacity = batchCapacity;
    }
    return qtrue;
}

static uint32_t MetalWorldFindOrCreateBatch(const Q3MetalWorldDrawCmd *draw,
                                            const Q3MetalWorldStage *stage,
                                            uint32_t stageIndex,
                                            uint32_t renderPass) {
    uint32_t i;
    for (i = 0; i < s_world.batchCount; ++i) {
        if (MetalWorldBatchCompatible(&s_world.batches[i], draw, stage,
                                      stageIndex, renderPass)) {
            return i;
        }
    }
    if (s_world.batchCount >= s_world.batchCapacity) {
        return UINT32_MAX;
    }
    i = s_world.batchCount++;
    Com_Memset(&s_world.batches[i], 0, sizeof(s_world.batches[i]));
    s_world.batches[i].renderPass = renderPass;
    s_world.batches[i].stageIndex = stageIndex;
    s_world.batches[i].draw = *draw;
    return i;
}

static uint32_t MetalWorldBuildBatchesForDraws(const Q3MetalWorldDrawCmd *draws,
                                                uint32_t drawCount,
                                                uint32_t passMask) {
    uint32_t maxEntries;
    uint32_t maxBatches;
    uint32_t drawIndex;
    uint32_t entryIndex;
    uint32_t batchIndex;
    uint32_t cursor;
    qboolean overflow;

    s_world.batchCount = 0;
    s_world.batchIndexCount = 0;
    s_world.batchEntryCount = 0;

    if (!s_world.loaded || s_world.indices == NULL || passMask == 0) {
        return 0;
    }

    if (draws == NULL || drawCount == 0) {
        return 0;
    }

    maxEntries = drawCount * Q3_METAL_MAX_STAGES;
    maxBatches = (maxEntries < 4096u) ? maxEntries : 4096u;
    if (!MetalWorldEnsureBatchCapacity(maxBatches, maxEntries, s_world.indexCount * Q3_METAL_MAX_STAGES)) {
        return 0;
    }
    if (s_world.batches == NULL || s_world.batchEntries == NULL ||
        s_world.batchIndices == NULL || s_world.batchWriteCursors == NULL) {
        return 0;
    }

    overflow = qfalse;
    for (drawIndex = 0; drawIndex < drawCount; ++drawIndex) {
        const Q3MetalWorldDrawCmd *draw = &draws[drawIndex];
        uint32_t stageCount;
        uint32_t stageIndex;

        if (draw->indexCount == 0) continue;
        if ((draw->flags & (Q3_METAL_WORLD_DRAWFLAG_SKY |
                            Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)) != 0) {
            continue;
        }
        if (draw->firstIndex >= s_world.indexCount ||
            draw->firstIndex + draw->indexCount > s_world.indexCount) {
            continue;
        }

        stageCount = draw->stageCount;
        if (stageCount > Q3_METAL_MAX_STAGES) stageCount = Q3_METAL_MAX_STAGES;
        for (stageIndex = 0; stageIndex < stageCount; ++stageIndex) {
            const Q3MetalWorldStage *stage = &draw->stages[stageIndex];
            uint32_t renderPass = MetalWorldStageRenderPass(stage);
            uint32_t mask = (renderPass < 32) ? (1u << renderPass) : 0u;
            if ((passMask & mask) == 0) continue;

            batchIndex = MetalWorldFindOrCreateBatch(draw, stage, stageIndex, renderPass);
            if (batchIndex == UINT32_MAX || s_world.batchEntryCount >= s_world.batchEntryCapacity) {
                overflow = qtrue;
                break;
            }
            s_world.batchEntries[s_world.batchEntryCount].drawIndex = drawIndex;
            s_world.batchEntries[s_world.batchEntryCount].stageIndex = stageIndex;
            s_world.batchEntries[s_world.batchEntryCount].batchIndex = batchIndex;
            s_world.batchEntryCount += 1;
            s_world.batches[batchIndex].indexCount += draw->indexCount;
            s_world.batchIndexCount += draw->indexCount;
        }
        if (overflow) break;
    }

    if (overflow || s_world.batchCount == 0 || s_world.batchIndexCount == 0 ||
        s_world.batchIndexCount > s_world.batchIndexCapacity) {
        s_world.batchCount = 0;
        s_world.batchIndexCount = 0;
        s_world.batchEntryCount = 0;
        return 0;
    }

    cursor = 0;
    for (batchIndex = 0; batchIndex < s_world.batchCount; ++batchIndex) {
        s_world.batches[batchIndex].firstIndex = cursor;
        s_world.batchWriteCursors[batchIndex] = cursor;
        cursor += s_world.batches[batchIndex].indexCount;
    }

    for (entryIndex = 0; entryIndex < s_world.batchEntryCount; ++entryIndex) {
        Q3MetalWorldBatchEntry *entry = &s_world.batchEntries[entryIndex];
        const Q3MetalWorldDrawCmd *draw;
        uint32_t writeCursor;
        if (entry->batchIndex >= s_world.batchCount || entry->drawIndex >= drawCount) continue;
        draw = &draws[entry->drawIndex];
        if (draw->indexCount == 0) continue;
        writeCursor = s_world.batchWriteCursors[entry->batchIndex];
        if (writeCursor + draw->indexCount > s_world.batchIndexCapacity) continue;
        Com_Memcpy(&s_world.batchIndices[writeCursor],
                   &s_world.indices[draw->firstIndex],
                   draw->indexCount * sizeof(uint32_t));
        s_world.batchWriteCursors[entry->batchIndex] = writeCursor + draw->indexCount;
    }

    return s_world.batchCount;
}

uint32_t Q3MetalRenderer_BuildWorldBatches(uint32_t passMask) {
    const Q3MetalWorldDrawCmd *draws = (s_world.visibleDrawsValid && s_world.visibleDraws != NULL)
        ? s_world.visibleDraws
        : s_world.draws;
    uint32_t drawCount = MetalWorldCurrentDrawCount();
    return MetalWorldBuildBatchesForDraws(draws, drawCount, passMask);
}

uint32_t Q3MetalRenderer_BuildWorldAllBatches(uint32_t passMask) {
    return MetalWorldBuildBatchesForDraws(s_world.draws, s_world.drawCount, passMask);
}

uint32_t Q3MetalRenderer_BuildWorldProbeBatches(float originX,
                                                float originY,
                                                float originZ,
                                                float maxDistance,
                                                uint32_t passMask) {
    vec3_t origin;
    origin[0] = originX;
    origin[1] = originY;
    origin[2] = originZ;
    MetalWorldBuildProbeDraws(origin, maxDistance);
    return MetalWorldBuildBatchesForDraws(s_world.probeDraws,
                                          s_world.probeDrawCount,
                                          passMask);
}

uint32_t Q3MetalRenderer_GetWorldProbeDrawCount(void) {
    return s_world.probeDrawCount;
}

const Q3MetalWorldDrawCmd *Q3MetalRenderer_GetWorldProbeDrawCommands(void) {
    return s_world.probeDraws;
}

const Q3MetalWorldBatchCmd *Q3MetalRenderer_GetWorldBatches(void) {
    return s_world.batches;
}

uint32_t Q3MetalRenderer_GetWorldBatchCount(void) {
    return s_world.batchCount;
}

const uint32_t *Q3MetalRenderer_GetWorldBatchIndices(void) {
    return s_world.batchIndices;
}

uint32_t Q3MetalRenderer_GetWorldBatchIndexCount(void) {
    return s_world.batchIndexCount;
}

/* ========================================================================== */

/* Keep this bounded to the stock diamond2cjumppad program. In particular,
 * additive overlays follow the lightmap; these are not the pre-lightmap
 * alpha masks represented by RT_CLASSIC_LAYERS. Reject unsupported modded
 * shader shapes instead of silently changing their evaluation order. */
static qboolean MetalWorldHasPostLightmapAdditiveLayers(const char *shaderName,
                                                        const metalShaderMap_t *entry) {
    static const char *const paths[4] = {
        "textures/sfx/bouncepad01_diamond2cTGA.tga", NULL,
        "textures/sfx/bouncepad01b_layer1.tga", "textures/sfx/jumppadsmall.tga"
    };
    const Q3MetalStage *glow, *ring;
    if (shaderName == NULL || Q_stricmp(shaderName, "textures/sfx/diamond2cjumppad") ||
        entry == NULL || entry->stageCount != 4 || entry->hasFog ||
        entry->isSky || entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < 4; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (st->useLightmap != (i == 1) ||
            (paths[i] && Q_stricmp(st->mapPath, paths[i])) ||
            st->alphaGen != 0 || st->alphaFunc != 0 || st->tcGen != 0 ||
            st->depthFunc != 0 || (i > 1 && st->depthWrite != 0) ||
            st->animFrameCount != 0 || st->deformWaveFunc != 0 ||
            st->deformMoveFunc != 0 || st->deformBulgeHeight != 0 ||
            st->autospriteMode != 0 || st->unsupportedRTStretchWave ||
            st->tcModCount != (i == 3 ? 1 : 0) ||
            st->wrapClampMode != (i == 3 ? 1 : 0) ||
            st->rgbGen != (i < 2 ? 0 : 3) ||
            st->rawSrcBlend != (i == 1 ? Q3_GL_DST_COLOR : Q3_GL_ONE) ||
            st->rawDstBlend != (i < 2 ? Q3_GL_ZERO : Q3_GL_ONE)) return qfalse;
    }
    glow = &entry->stages[2];
    ring = &entry->stages[3];
    /* Exact authored numeric shape; equality also rejects NaNs. These
     * decimal literals are parsed to the same float values by the parser. */
    return glow->rgbWaveFunc == 1 && glow->rgbWaveBase == 0.5f &&
           glow->rgbWaveAmp == 0.5f && glow->rgbWavePhase == 0.0f &&
           glow->rgbWaveFreq == 1.5f && ring->rgbWaveFunc == 3 &&
           ring->rgbWaveBase == 0.5f && ring->rgbWaveAmp == 0.5f &&
           ring->rgbWavePhase == 0.25f && ring->rgbWaveFreq == 1.5f &&
           ring->tcMods[0].type == 6 && ring->tcMods[0].params[0] == 1.2f &&
           ring->tcMods[0].params[1] == 0.8f && ring->tcMods[0].params[2] == 0.0f &&
           ring->tcMods[0].params[3] == 1.5f;
}

/* The stock computer panel's replacement PBR tile already contains the
 * finished glyph. It cannot be used as either the blank animated underlay
 * or each live glyph frame. Keep only this exact authored program classic. */
static qboolean MetalWorldHasClassicComputerAnimation(const char *shaderName,
                                                       const metalShaderMap_t *entry) {
    static const char *const frames[7] = {
        "textures/sfx/compscreen/letters1.tga", "textures/sfx/compscreen/letters2.tga",
        "textures/sfx/compscreen/letters3.tga", "textures/sfx/compscreen/letters5.tga",
        "textures/sfx/compscreen/letters4.tga", "textures/sfx/compscreen/letters5.tga",
        "textures/sfx/compscreen/letters5.tga"
    };
    const Q3MetalStage *glyph;
    if (shaderName == NULL || Q_stricmp(shaderName, "textures/sfx/computer_blocks17") ||
        entry == NULL || entry->stageCount != 3 || entry->hasFog || entry->isSky ||
        entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < 3; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (st->useLightmap != (i == 1) || st->alphaGen != 0 || st->alphaFunc != 0 ||
            st->tcGen != 0 || st->tcModCount != 0 || st->wrapClampMode != 0 ||
            st->deformWaveFunc != 0 || st->deformMoveFunc != 0 ||
            st->deformBulgeHeight != 0 || st->autospriteMode != 0 || st->depthFunc != 0 ||
            (i == 2 && st->depthWrite != 0) || st->rgbGen != (i == 2 ? 3 : 0) ||
            st->animFrameCount != (i == 2 ? 7 : 0) ||
            st->rawSrcBlend != (i == 1 ? Q3_GL_DST_COLOR : Q3_GL_ONE) ||
            st->rawDstBlend != (i == 2 ? Q3_GL_ONE : Q3_GL_ZERO)) return qfalse;
    }
    if (Q_stricmp(entry->stages[0].mapPath, "textures/sfx/computer_blocks17.tga")) return qfalse;
    glyph = &entry->stages[2];
    if (glyph->animFps != 2.0f || glyph->rgbWaveFunc != 5 ||
        glyph->rgbWaveBase != 0.0f || glyph->rgbWaveAmp != 1.0f ||
        glyph->rgbWavePhase != 0.0f || glyph->rgbWaveFreq != 2.0f) return qfalse;
    for (int i = 0; i < 7; ++i) {
        if (Q_stricmp(glyph->animFrames[i], frames[i])) return qfalse;
    }
    return qtrue;
}

/* Only these stock programs are covered by the three-layer, full-additive
 * RT carrier evaluator. Do not admit arbitrary blend/deform/envmap shaders. */
static qboolean MetalWorldHasClassicFlameCarrier(const char *shaderName,
                                                  const metalShaderMap_t *entry) {
    static const char *const names[] = {
        "textures/sfx/flame1", "textures/sfx/flame1side", "textures/sfx/flame2",
        "textures/sfx/flame1_hell", "textures/sfx/xflame1", "textures/sfx/xflame1side"
    };
    static const char *const frames[8] = {
        "textures/sfx/flame1.tga", "textures/sfx/flame2.tga",
        "textures/sfx/flame3.tga", "textures/sfx/flame4.tga",
        "textures/sfx/flame5.tga", "textures/sfx/flame6.tga",
        "textures/sfx/flame7.tga", "textures/sfx/flame8.tga"
    };
    qboolean named = qfalse;
    if (shaderName == NULL || entry == NULL || entry->stageCount != 3 ||
        entry->hasFog || entry->isSky || entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < (int)(sizeof(names) / sizeof(names[0])); ++i) {
        if (!Q_stricmp(shaderName, names[i])) { named = qtrue; break; }
    }
    if (!named) return qfalse;
    for (int i = 0; i < 3; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (st->useLightmap != 0 || st->cullMode != 0 || st->alphaGen != 0 ||
            st->alphaFunc != 0 || st->tcGen != 0 || st->tcModCount != 0 ||
            st->wrapClampMode != 0 || st->deformWaveFunc != 0 || st->deformMoveFunc != 0 ||
            st->deformBulgeHeight != 0 || st->autospriteMode != 0 || st->depthFunc != 0 ||
            st->depthWrite != 0 || st->rgbGen != 3 ||
            st->rawSrcBlend != Q3_GL_ONE || st->rawDstBlend != Q3_GL_ONE) return qfalse;
        if (i < 2) {
            if (st->animFrameCount != 8 || st->animFps != 10.0f ||
                st->rgbWaveFunc != (i == 0 ? 5 : 4) || st->rgbWaveBase != 0.0f ||
                st->rgbWaveAmp != 1.0f || st->rgbWavePhase != 0.0f ||
                st->rgbWaveFreq != 10.0f) return qfalse;
            for (int f = 0; f < 8; ++f) {
                if (Q_stricmp(st->animFrames[f], frames[(f + i) % 8])) return qfalse;
            }
        } else if (st->animFrameCount != 0 || st->rgbWaveFunc != 1 ||
                   st->rgbWaveBase != 0.6f || st->rgbWaveAmp != 0.2f ||
                   st->rgbWavePhase != 0.0f || st->rgbWaveFreq != 0.6f ||
                   Q_stricmp(st->mapPath, "textures/sfx/flameball.tga")) return qfalse;
    }
    return qtrue;
}

/* The edge is an opaque vertex-lit base plus a pulsing additive overlay,
 * not a transparent carrier. Its captured PBR replacement bakes in the
 * glow and loses the original 1.5 Hz pulse. Admit only this exact program. */
static qboolean MetalWorldHasClassicTeleporterEdge(const char *name,
                                                   const metalShaderMap_t *entry) {
    if (name == NULL || Q_stricmp(name, "models/mapobjects/teleporter/teleporter_edge") ||
        entry == NULL || entry->stageCount != 2 || entry->hasFog ||
        entry->isSky || entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < 2; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (st->useLightmap || st->cullMode != METAL_SHADER_CULL_BACK ||
            st->alphaGen || st->alphaFunc || st->tcGen || st->tcModCount ||
            st->unsupportedRTStretchWave || st->wrapClampMode ||
            st->deformWaveFunc || st->deformMoveFunc || st->deformBulgeHeight ||
            st->autospriteMode || st->depthFunc || st->depthWrite || st->animFrameCount ||
            st->rgbGen != (i == 0 ? 1 : 3) ||
            st->rawSrcBlend != Q3_GL_ONE ||
            st->rawDstBlend != (i == 0 ? Q3_GL_ZERO : Q3_GL_ONE) ||
            Q_stricmp(st->mapPath, i == 0 ? "models/mapobjects/teleporter/teleporter_edge.tga" :
                                         "models/mapobjects/teleporter/teleporter_edge2.tga")) return qfalse;
    }
    const Q3MetalStage *pulse = &entry->stages[1];
    return pulse->rgbWaveFunc == 5 && pulse->rgbWaveBase == 0.0f &&
           pulse->rgbWaveAmp == 1.0f && pulse->rgbWavePhase == 0.2f &&
           pulse->rgbWaveFreq == 1.5f;
}

/* Saved views: these stock additive teleporter programs use the same
 * bounded carrier evaluator as flames, with independent scrolling UVs. */
static qboolean MetalWorldHasClassicTeleporterCarrier(const char *name,
                                                       const metalShaderMap_t *entry) {
    int count = 0;
    if (!Q_stricmp(name, "models/mapobjects/teleporter/energy")) count = 3;
    else if (!Q_stricmp(name, "models/mapobjects/teleporter/transparency") ||
             !Q_stricmp(name, "models/mapobjects/teleporter/widget")) count = 2;
    if (!count || entry == NULL || entry->stageCount != count || entry->hasFog ||
        entry->isSky || entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < count; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (st->useLightmap || st->cullMode || st->alphaGen || st->alphaFunc ||
            st->tcGen || st->tcModCount > 4 || st->unsupportedRTStretchWave ||
            st->wrapClampMode || st->deformWaveFunc || st->deformMoveFunc ||
            st->deformBulgeHeight || st->autospriteMode || st->depthFunc ||
            st->depthWrite || st->animFrameCount || !st->mapPath[0] ||
            (st->rgbGen != 0 && st->rgbGen != 3) ||
            st->rawSrcBlend != Q3_GL_ONE || st->rawDstBlend != Q3_GL_ONE) return qfalse;
    }
    return qtrue;
}

/* Baphomet is a scrolling opaque fire stage beneath a stationary alpha
 * mask lit by BSP vertex color, without a lightmap stage. */
static qboolean MetalWorldHasClassicBaphomet(const char *name,
                                            const metalShaderMap_t *entry) {
    if (Q_stricmp(name, "models/mapobjects/baph/baphomet_gold") || entry == NULL ||
        entry->stageCount != 2 || entry->hasFog || entry->isSky ||
        entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < 2; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (st->useLightmap || st->alphaGen || st->alphaFunc || st->tcGen ||
            st->tcModCount > 4 || st->unsupportedRTStretchWave ||
            st->wrapClampMode || st->deformWaveFunc || st->deformMoveFunc ||
            st->deformBulgeHeight || st->autospriteMode || st->depthFunc ||
            st->depthWrite || st->animFrameCount ||
            st->rgbGen != (i == 0 ? 0 : 1) || st->blendMode != (i == 0 ? 0 : 2) ||
            (i == 1 && st->tcModCount != 0)) return qfalse;
    }
    return qtrue;
}

/* The four-stage water program multiplies the destination three times,
 * then adds a moving highlight. Partial-alpha RT shading cannot express it.
 * Preserve the existing raster result only for this validated program. */
static qboolean MetalWorldPreservesClassicWater(const char *name,
                                                const metalShaderMap_t *entry) {
    static const char *const paths[] = {
        "textures/liquids/pool3d_5c2.tga", "textures/liquids/pool3d_6c2.tga",
        "textures/liquids/pool3d_3c2.tga", "textures/liquids/pool3d_4b2.tga"
    };
    if (Q_stricmp(name, "textures/liquids/calm_poollight") || entry == NULL ||
        entry->stageCount != 4 || entry->hasFog || entry->isSky ||
        entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < 4; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if (Q_stricmp(st->mapPath, paths[i]) || st->useLightmap || st->cullMode ||
            st->rgbGen || st->alphaGen || st->alphaFunc || st->tcGen ||
            st->depthWrite || st->depthFunc || st->animFrameCount ||
            st->rawSrcBlend != (i < 3 ? Q3_GL_DST_COLOR : Q3_GL_ONE) ||
            st->rawDstBlend != (i < 3 ? Q3_GL_ZERO : Q3_GL_ONE)) return qfalse;
    }
    return qtrue;
}

/* Only this validated stock program has identical stationary base/mask
 * samples, and exactly one additive waveform before that mask. The raster
 * contribution correction relies on those identities, not a name alone. */
static qboolean MetalWorldHasClassicMaskedAdditive(const char *shaderName,
                                                   const metalShaderMap_t *entry) {
    static const char *const paths[3] = {
        "textures/base_wall/metalfloor_wall_15ow.tga",
        "textures/sfx/hologirl.tga",
        "textures/base_wall/metalfloor_wall_15ow.tga"
    };
    static const uint32_t src[4] = { Q3_GL_ONE, Q3_GL_ONE, Q3_GL_SRC_ALPHA, Q3_GL_DST_COLOR };
    static const uint32_t dst[4] = { Q3_GL_ZERO, Q3_GL_ONE, Q3_GL_ONE_MINUS_SRC_ALPHA, Q3_GL_ZERO };
    if (shaderName == NULL || Q_stricmp(shaderName, "textures/base_wall/metalfloor_wall_15ow") ||
        entry == NULL || entry->stageCount != 4 || entry->hasFog || entry->isSky ||
        entry->isPortal || entry->isNoDraw) return qfalse;
    for (int i = 0; i < 4; ++i) {
        const Q3MetalStage *st = &entry->stages[i];
        if ((i < 3 && Q_stricmp(st->mapPath, paths[i])) ||
            st->useLightmap != (i == 3) || st->rgbGen != 0 || st->alphaGen != 0 ||
            st->alphaFunc != 0 || st->tcGen != 0 || st->wrapClampMode != 0 ||
            st->animFrameCount != 0 || st->tcModCount != (i == 1 ? 2 : 0) ||
            st->rawSrcBlend != src[i] || st->rawDstBlend != dst[i] ||
            st->depthWrite != 0 || st->depthFunc != 0 ||
            st->deformWaveFunc != 0 || st->deformMoveFunc != 0 ||
            st->deformBulgeHeight != 0 || st->autospriteMode != 0 ||
            st->unsupportedRTStretchWave) return qfalse;
    }
    const Q3MetalStage *wave = &entry->stages[1];
    return wave->tcMods[0].type == 4 && wave->tcMods[0].params[0] == 2.0f &&
           wave->tcMods[0].params[1] == 0.4f && wave->tcMods[1].type == 1 &&
           wave->tcMods[1].params[0] == 6.0f && wave->tcMods[1].params[1] == 0.6f;
}

static void MetalWorldEmitSurfaceStages(const char *shaderName,
                                        qhandle_t lightmapHandle,
                                        qhandle_t skyOverrideTexture,
                                        qboolean hasLightmap,
                                        uint32_t worldFlags,
                                        uint32_t fogIndex,
                                        uint32_t firstIndexForDraw,
                                        uint32_t indexCountForDraw,
                                        uint32_t *drawCursorPtr) {
    const metalShaderMap_t *_e;
    int _s;
    int _emitted;
    int _combinedLightmapBaseStage;
    qboolean _combinedLightmap;
    qhandle_t _pbrShaderOwnerTex = 0;
    qhandle_t _pbrClassicOwnerTex = 0;
    qhandle_t _pbrOwnerTex = 0;
    const char *_pbrClassicSource = NULL;

    if (shaderName == NULL || drawCursorPtr == NULL || indexCountForDraw == 0) {
        return;
    }

    _e = ShaderMap_LookupEntry(shaderName);
    /* These stock surfaces have one opaque animated core below masked
     * layers and a final lightmap. A whole-surface PBR owner must not inherit
     * the core's scrolling/scaling or replace its stationary outer mask.
     * Reuse the existing layer compositor, with the exact supported shader
     * shape checked so mod replacements cannot acquire unsupported semantics. */
    int _classicLayerStageCount = 0;
    if (!Q_stricmp(shaderName, "textures/gothic_block/blocks18cgeomtrnx") ||
        !Q_stricmp(shaderName, "textures/gothic_block/killblockgeomtrn")) {
        _classicLayerStageCount = 5;
    } else if (!Q_stricmp(shaderName, "textures/gothic_floor/largerblock3b_ow")) {
        _classicLayerStageCount = 3;
    }
    /* The other Q3DM1 masked UV programs use the same ordered compositor:
     * animated opaque core, alpha masks, then lightmap. Preserve each stage's
     * own texture/UVs instead of substituting its whole-surface PBR owner.
     * Keep the accepted rocket-area eligibility above unchanged. */
    qboolean _additionalClassicLayers = qfalse;
    if (!Q_stricmp(shaderName, "textures/gothic_door/skullarch_b") ||
        !Q_stricmp(shaderName, "textures/gothic_block/demon_block15fx") ||
        /* Saved-view regressions: the electric/fire/computer underlay owns
         * its tcMods; the opaque tile mask must remain stationary. */
        !Q_stricmp(shaderName, "textures/base_floor/diamond2c_ow") ||
        !Q_stricmp(shaderName, "textures/base_wall/concrete_ow") ||
        !Q_stricmp(shaderName, "textures/gothic_block/blocks18b_ow") ||
        !Q_stricmp(shaderName, "textures/base_wall/atech1_alpha")) {
        _classicLayerStageCount = 3;
        _additionalClassicLayers = qtrue;
    } else if (!Q_stricmp(shaderName, "textures/gothic_floor/center2trn")) {
        _classicLayerStageCount = 4;
        _additionalClassicLayers = qtrue;
    }
    if (!Q_stricmp(shaderName, "textures/base_wall/metaltechgeomtrn")) {
        _classicLayerStageCount = 5;
        _additionalClassicLayers = qtrue;
    }
    if (MetalWorldHasClassicBaphomet(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS;
    }
    if (_classicLayerStageCount != 0 && _e != NULL &&
        _e->stageCount == _classicLayerStageCount) {
        qboolean layered = qtrue;
        const int lastStage = _classicLayerStageCount - 1;
        for (int si = 0; si < _classicLayerStageCount; ++si) {
            const Q3MetalStage *st = &_e->stages[si];
            if (st->rgbGen != 0 || st->alphaGen != 0 || st->alphaFunc != 0 ||
                st->tcGen != 0 || st->animFrameCount != 0 ||
                (si == 0 && (st->blendMode != 0 || st->useLightmap)) ||
                (si > 0 && si < lastStage && (st->blendMode != 2 || st->useLightmap)) ||
                (si == lastStage && (!st->useLightmap || st->tcModCount != 0))) {
                layered = qfalse;
            }
        }
        if (layered && _additionalClassicLayers) {
            /* The existing RT evaluator supports repeat UVs and sin stretch,
             * but not deformation, generated UVs or depth/alpha-test effects. */
            if (_e->hasFog || _e->isSky || _e->isPortal || _e->isNoDraw ||
                _e->stages[lastStage - 1].tcModCount != 0) layered = qfalse;
            for (int si = 0; si < _classicLayerStageCount; ++si) {
                const Q3MetalStage *st = &_e->stages[si];
                if (st->wrapClampMode != 0 || st->unsupportedRTStretchWave ||
                    st->tcModCount > 4 || st->deformWaveFunc != 0 ||
                    st->deformMoveFunc != 0 || st->deformBulgeHeight != 0 ||
                    st->autospriteMode != 0 || st->depthFunc != 0 ||
                    st->depthWrite != 0) layered = qfalse;
            }
        }
        if (layered) worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS;
    }
    if (MetalWorldPreservesClassicWater(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER;
    }
    qhandle_t _classicMaskTexture = 0;
    if (MetalWorldHasClassicMaskedAdditive(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS |
                      Q3_METAL_WORLD_DRAWFLAG_CLASSIC_MASKED_ADDITIVE;
        static qboolean loggedEligibility = qfalse;
        if (!loggedEligibility) {
            loggedEligibility = qtrue;
            MetalTelemetryPrintf("metal_classic_mask", PRINT_ALL,
                "[Q3-CLASSIC-MASK] eligible shader='%s' stages=4 original=1 height=0 separateLightmap=1\n",
                shaderName);
        }
    }
    _emitted = 0;
    _combinedLightmapBaseStage = MetalShaderCombinedLightmapBaseStage(_e, hasLightmap, lightmapHandle);
    _combinedLightmap = (_combinedLightmapBaseStage >= 0) ? qtrue : qfalse;
    if (_combinedLightmapBaseStage == 0 &&
        MetalWorldHasPostLightmapAdditiveLayers(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_POST_LIGHTMAP_LAYERS;
    }
    if (_combinedLightmapBaseStage == 0 && MetalWorldHasClassicComputerAnimation(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_POST_LIGHTMAP_LAYERS |
                      Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS;
    }
    if (MetalWorldHasClassicTeleporterEdge(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_POST_LIGHTMAP_LAYERS |
                      Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS;
    }
    if (MetalWorldHasClassicFlameCarrier(shaderName, _e) ||
        MetalWorldHasClassicTeleporterCarrier(shaderName, _e)) {
        worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_POST_LIGHTMAP_LAYERS |
                      Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS |
                      Q3_METAL_WORLD_DRAWFLAG_RT_ADDITIVE_CARRIER;
        if (_e->stageCount == 2) worldFlags |= Q3_METAL_WORLD_DRAWFLAG_RT_TWO_STAGE_CARRIER;
    }
    if (_e != NULL) {
        q3_pbr_log_classification(shaderName, _e->pbrMatClass);
    }
    EmitMetalStageAudit(shaderName, _e);

    if (_e != NULL && _e->hasFog) {
        Q3MetalStage _fogStage;
        uint32_t _dstIdx;
        if (fogIndex == Q3_METAL_NO_FOG) {
            return;
        }
        _dstIdx = (*drawCursorPtr)++;
        Com_Memset(&_fogStage, 0, sizeof(_fogStage));
        _fogStage.blendMode = 2;
        RawBlendFromMode(_fogStage.blendMode, &_fogStage.rawSrcBlend, &_fogStage.rawDstBlend);
        _fogStage.cullMode = _e->cullMode;
        _fogStage.depthWrite = 0;
        SetupWorldDraw(&s_world.draws[_dstIdx], firstIndexForDraw, indexCountForDraw,
                       EnsureWhiteTexture(),
                       worldFlags | Q3_METAL_WORLD_DRAWFLAG_FOG_OVERLAY |
                           Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY,
                       fogIndex);
        AddWorldDrawStage(&s_world.draws[_dstIdx], EnsureWhiteTexture(), &_fogStage);
        EmitMetalDrawPlan(shaderName, -2, &s_world.draws[_dstIdx], &_fogStage,
                          EnsureWhiteTexture(), qfalse);
        return;
    }

    /* surfaceparm nodraw: utility brushes (caulk, hint, clip family,
     * areaportal, clusterportal, donotenter, trigger, origin, skip) must
     * never reach the GPU. Skipping the emission here suppresses the
     * translucent grey light-projection cones, the gigantic opaque sky-
     * cover plane on q3dm17, and the gray "carrier rectangle" co-located
     * with torches that was being misattributed to flame texture noise. */
    if (_e != NULL && _e->isNoDraw) {
        return;
    }

    if (_e != NULL && _e->stageCount > 0) {
        _pbrShaderOwnerTex = WorldShaderNamedPBRHandle(shaderName, _e);
        if (_pbrShaderOwnerTex == 0) {
            _pbrClassicOwnerTex = WorldShaderClassicDiffuseHandle(
                shaderName, _e, &_pbrClassicSource);
        }
        _pbrOwnerTex = WorldShaderOwnerPBRHandle(_e);
        for (_s = 0; _s < _e->stageCount; ++_s) {
            const Q3MetalStage *_st = &_e->stages[_s];
            Q3MetalStage _drawStage;
            qhandle_t _tex;
            uint32_t _dstIdx;
            uint32_t _drawFlags;
            if (_combinedLightmap && _st->useLightmap) {
                continue;
            }
            _drawStage = *_st;
            _drawStage.cullMode = _e->cullMode;
            if (_combinedLightmap && _s == _combinedLightmapBaseStage && _drawStage.blendMode == 3) {
                _drawStage.blendMode = 0;
                RawBlendFromMode(_drawStage.blendMode, &_drawStage.rawSrcBlend, &_drawStage.rawDstBlend);
                _drawStage.depthWrite = 1;
            }
            /* Authored opaque underlay establishes whole-shader coverage/depth.
             * PBR owner selection cannot discard it. */
            /* Suppress rgbGen=wave on light-fixture stages with additivefull (GL_ONE/GL_ONE) blending.
             * Light overlays like textures/base_light/s_proto_light should be static, not pulsing.
             * The wave animation creates visible "rotating ovals" artifacts around the lights. */
            if (shaderName != NULL && Q_stristr(shaderName, "light") != NULL &&
                _drawStage.blendMode == 5 && /* 5 = additivefull (GL_ONE/GL_ONE) */
                _drawStage.rgbGen == 3) {  /* 3 = wave */
                _drawStage.rgbGen = 0;     /* 0 = identity (static, no animation) */
                _drawStage.rgbWaveFunc = 0;
                _drawStage.rgbWaveBase = 0.0f;
                _drawStage.rgbWaveAmp = 0.0f;
                _drawStage.rgbWavePhase = 0.0f;
                _drawStage.rgbWaveFreq = 0.0f;
            }
            if (_st->animFrameCount > 0) {
                int _idx;
                float _fps = (_st->animFps > 0.0f) ? _st->animFps : 8.0f;
                _idx = (int)(Q3MetalRenderer_DiagnosticShaderTime((float)cls.realtime * 0.001f) * _fps) % _st->animFrameCount;
                if (_idx < 0) _idx = 0;
                if (_st->animTextures[_idx] == 0) {
                    ((Q3MetalStage *)_st)->animTextures[_idx] = RegisterTexture(_st->animFrames[_idx]);
                }
                _tex = _st->animTextures[_idx];
            } else if (_st->useLightmap) {
                _tex = lightmapHandle;
            } else if (_s == 0 && skyOverrideTexture != 0) {
                _tex = skyOverrideTexture;
            } else {
                _tex = (_st->mapPath[0] != '\0') ? RegisterTexture(_st->mapPath) : 0;
            }
            if (_tex == 0) continue;
            _dstIdx = (*drawCursorPtr)++;
            _drawFlags = worldFlags;
            if (_combinedLightmap && _s == _combinedLightmapBaseStage) {
                _drawFlags |= Q3_METAL_WORLD_DRAWFLAG_COMBINED_LIGHTMAP;
            }
            SetupWorldDraw(&s_world.draws[_dstIdx], firstIndexForDraw, indexCountForDraw,
                           hasLightmap ? lightmapHandle : EnsureWhiteTexture(), _drawFlags, fogIndex);
            if (s_world.animShaderSlots && s_pendingAnimSlot >= 0 && _st->animFrameCount > 0) {
                s_world.animShaderSlots[_dstIdx] = s_pendingAnimSlot * Q3_MAX_STAGES + _s;
                s_world.animatedDrawCount += 1;
            }
            if (_s == 0 &&
                (worldFlags & Q3_METAL_WORLD_DRAWFLAG_CLASSIC_MASKED_ADDITIVE) != 0) {
                // Base and mask use the same original path; preserve registration order.
                _classicMaskTexture = _tex;
            }
            AddWorldDrawStage(&s_world.draws[_dstIdx], _tex, &_drawStage);
            if (_st->useLightmap == 0 &&
                s_world.draws[_dstIdx].stageCount > 0 &&
                ((_pbrShaderOwnerTex != 0 && _pbrShaderOwnerTex != _tex) ||
                 (_pbrShaderOwnerTex == 0 && _pbrClassicOwnerTex != 0 &&
                  _pbrClassicOwnerTex != _tex) ||
                 (_pbrShaderOwnerTex == 0 && _pbrOwnerTex != 0 &&
                  _pbrOwnerTex != _tex && WorldMapPathIsClassicEffectLayer(_st->mapPath)))) {
                uint32_t _stageSlot = s_world.draws[_dstIdx].stageCount - 1;
                qhandle_t _materialTex = (_pbrShaderOwnerTex != 0)
                    ? _pbrShaderOwnerTex
                    : ((_pbrClassicOwnerTex != 0) ? _pbrClassicOwnerTex : _pbrOwnerTex);
                const char *_materialSource = (_pbrShaderOwnerTex != 0)
                    ? "shader-name"
                    : ((_pbrClassicOwnerTex != 0) ? "classic-diffuse" : "concrete-stage");
                s_world.draws[_dstIdx].stages[_stageSlot].pbrMaterialHandle = (uint32_t)_materialTex;
                if (MetalVerboseAuditEnabled()) {
                    static char s_ownerSeen[32][MAX_QPATH];
                    static int s_ownerSeenCount = 0;
                    qboolean seen = qfalse;
                    int oi;
                    for (oi = 0; oi < s_ownerSeenCount; ++oi) {
                        if (!Q_stricmp(s_ownerSeen[oi], shaderName)) { seen = qtrue; break; }
                    }
                    if (!seen) {
                        const metalTexture_t *ownerTex = FindTextureByHandle(_materialTex);
                        if (s_ownerSeenCount < (int)(sizeof(s_ownerSeen) / sizeof(s_ownerSeen[0]))) {
                            Q_strncpyz(s_ownerSeen[s_ownerSeenCount++], shaderName, MAX_QPATH);
                        }
                        MetalTelemetryPrintf("metal_pbr_owner", PRINT_ALL,
                            "[Q3-PBR] world owner-material shader='%s' stage='%s' ownerHandle=%u owner='%s' source=%s classicSource='%s'\n",
                            shaderName,
                            _st->mapPath,
                            (unsigned)_materialTex,
                            ownerTex ? ownerTex->name : "(no-tex)",
                            _materialSource,
                            _pbrClassicSource ? _pbrClassicSource : "-");
                    }
                }
            }
            if ((worldFlags & Q3_METAL_WORLD_DRAWFLAG_CLASSIC_MASKED_ADDITIVE) != 0 &&
                _st->useLightmap == 0 && s_world.draws[_dstIdx].stageCount > 0) {
                /* This family has no PBR replacement sidecars. Its existing
                 * owner handle carries the ORIGINAL stationary mask binding. */
                s_world.draws[_dstIdx].stages[s_world.draws[_dstIdx].stageCount - 1].pbrMaterialHandle =
                    (uint32_t)_classicMaskTexture;
            }
            EmitMetalDrawPlan(shaderName, _s, &s_world.draws[_dstIdx], &_drawStage, _tex, qfalse);
            _emitted += 1;
        }
    }

    if (_e == NULL || _e->stageCount == 0 || _emitted == 0) {
        qhandle_t _tex = (skyOverrideTexture != 0) ? skyOverrideTexture : RegisterTexture(shaderName);
        if (_tex != 0) {
            uint32_t _dstIdx = (*drawCursorPtr)++;
            uint32_t _drawFlags = worldFlags;
            if (_combinedLightmap) {
                _drawFlags |= Q3_METAL_WORLD_DRAWFLAG_COMBINED_LIGHTMAP;
            }
            SetupWorldDraw(&s_world.draws[_dstIdx], firstIndexForDraw, indexCountForDraw,
                           hasLightmap ? lightmapHandle : EnsureWhiteTexture(), _drawFlags, fogIndex);
            if (s_world.animShaderSlots && s_pendingAnimSlot >= 0) {
                s_world.animShaderSlots[_dstIdx] = s_pendingAnimSlot;
                s_world.animatedDrawCount += 1;
            }
            AddWorldDrawStageSimple(&s_world.draws[_dstIdx], _tex, 0, 0, 0);
            if (s_world.draws[_dstIdx].stageCount > 0) {
                Q3MetalStage _simple;
                Com_Memset(&_simple, 0, sizeof(_simple));
                _simple.cullMode = METAL_SHADER_CULL_BACK;
                _simple.depthWrite = 1;
                EmitMetalDrawPlan(shaderName, 0, &s_world.draws[_dstIdx], &_simple, _tex, qfalse);
                _emitted += 1;
            }
        }
    }

    if (!_combinedLightmap && hasLightmap && lightmapHandle != 0 &&
        _emitted > 0 && shaderShouldInjectImplicitLightmap(_e)) {
        uint32_t _ldst = (*drawCursorPtr)++;
        SetupWorldDraw(&s_world.draws[_ldst], firstIndexForDraw, indexCountForDraw,
                       lightmapHandle, worldFlags, fogIndex);
        AddWorldDrawLightmapBaseStage(&s_world.draws[_ldst], lightmapHandle, _e,
                                      /*blendMode=*/3, /*depthWrite=*/0);
    }

    if (fogIndex != Q3_METAL_NO_FOG && MetalShaderShouldEmitFogPass(_e, _emitted)) {
        Q3MetalStage _fogStage;
        uint32_t _fdst;
        Com_Memset(&_fogStage, 0, sizeof(_fogStage));
        /* Fog replays the same deformed surface as the base pass. FP_EQUAL
         * requires identical vertex positions, including animated geometry. */
        if (_e != NULL && _e->stageCount > 0) {
            _fogStage.deformWaveFunc = _e->stages[0].deformWaveFunc;
            _fogStage.deformWaveDiv = _e->stages[0].deformWaveDiv;
            _fogStage.deformWaveBase = _e->stages[0].deformWaveBase;
            _fogStage.deformWaveAmp = _e->stages[0].deformWaveAmp;
            _fogStage.deformWavePhase = _e->stages[0].deformWavePhase;
            _fogStage.deformWaveFreq = _e->stages[0].deformWaveFreq;
            _fogStage.deformMoveFunc = _e->stages[0].deformMoveFunc;
            _fogStage.deformMoveVector[0] = _e->stages[0].deformMoveVector[0];
            _fogStage.deformMoveVector[1] = _e->stages[0].deformMoveVector[1];
            _fogStage.deformMoveVector[2] = _e->stages[0].deformMoveVector[2];
            _fogStage.deformMoveBase = _e->stages[0].deformMoveBase;
            _fogStage.deformMoveAmp = _e->stages[0].deformMoveAmp;
            _fogStage.deformMovePhase = _e->stages[0].deformMovePhase;
            _fogStage.deformMoveFreq = _e->stages[0].deformMoveFreq;
            _fogStage.deformBulgeWidth = _e->stages[0].deformBulgeWidth;
            _fogStage.deformBulgeHeight = _e->stages[0].deformBulgeHeight;
            _fogStage.deformBulgeSpeed = _e->stages[0].deformBulgeSpeed;
            _fogStage.autospriteMode = _e->stages[0].autospriteMode;
        }
        _fogStage.blendMode = 2;
        RawBlendFromMode(_fogStage.blendMode, &_fogStage.rawSrcBlend, &_fogStage.rawDstBlend);
        _fogStage.cullMode = (_e != NULL) ? _e->cullMode : METAL_SHADER_CULL_BACK;
        _fogStage.depthWrite = 0;
        _fdst = (*drawCursorPtr)++;
        SetupWorldDraw(&s_world.draws[_fdst], firstIndexForDraw, indexCountForDraw,
                       EnsureWhiteTexture(), worldFlags | Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY, fogIndex);
        AddWorldDrawStage(&s_world.draws[_fdst], EnsureWhiteTexture(), &_fogStage);
    }
}

/* ========================================================================== */

static qboolean LoadWorldMapData(const char *name) {
    void *fileBuffer = NULL;
    dheader_t *header;
    dshader_t *shaders;
    drawVert_t *drawVerts;
    int *drawIndexes;
    dsurface_t *surfaces;
    int shaderCount;
    int drawVertCount;
    int drawIndexCount;
    int surfaceCount;
    /* This mesh is shared by raster and RT. The parallel BSP mark-fragment
     * grid uses r_subdivisions (world-space error); this evaluator uses a
     * uniform segment count to keep neighboring Bezier edges sampled alike. */
    cvar_t *patchQuality = ri.Cvar_Get("r_metal_patch_subdivisions", "16",
                                     CVAR_ARCHIVE_ND | CVAR_LATCH);
    int patchSubdivisions = patchQuality ? patchQuality->integer : Q3_METAL_PATCH_SUBDIVISIONS_DEFAULT;
    if (patchSubdivisions < 1) patchSubdivisions = 1;
    if (patchSubdivisions > 64) patchSubdivisions = 64;
    int i;
    uint32_t totalVertices = 0;
    uint32_t totalIndices = 0;
    uint32_t totalDraws = 0;
    uint32_t vertexCursor = 0;
    uint32_t indexCursor = 0;
    uint32_t drawCursor = 0;
    uint32_t skyDraws = 0;
    uint32_t planarDraws = 0;
    uint32_t patchDraws = 0;
    uint32_t triSoupDraws = 0;
    uint32_t skippedNoDrawSurfaces = 0;

    /* STEP 9: start from zero. The previous default of NOCULL forced
     * every world surface two-sided regardless of its shader's cull
     * directive — a leftover from before per-stage culling (STEP 6)
     * worked. Individual draws still OR in the appropriate flags
     * (LIGHTMAP_MULTIPLY, SKY, PORTAL, etc) as they're assembled. */
    static const uint32_t defaultWorldFlags = 0;

    if (ri.FS_ReadFile(name, &fileBuffer) <= 0 || fileBuffer == NULL) {
        ri.Printf(PRINT_WARNING, "Metal world: failed to read BSP '%s'\n", name);
        return qfalse;
    }

    header = (dheader_t *)fileBuffer;
    if (LittleLong(header->version) != BSP_VERSION) {
        ri.Printf(PRINT_WARNING, "Metal world: '%s' has unsupported BSP version %d\n", name, LittleLong(header->version));
        ri.FS_FreeFile(fileBuffer);
        return qfalse;
    }

    drawVerts = (drawVert_t *)((byte *)fileBuffer + LittleLong(header->lumps[LUMP_DRAWVERTS].fileofs));
    drawIndexes = (int *)((byte *)fileBuffer + LittleLong(header->lumps[LUMP_DRAWINDEXES].fileofs));
    surfaces = (dsurface_t *)((byte *)fileBuffer + LittleLong(header->lumps[LUMP_SURFACES].fileofs));
    shaders = (dshader_t *)((byte *)fileBuffer + LittleLong(header->lumps[LUMP_SHADERS].fileofs));

    shaderCount = LittleLong(header->lumps[LUMP_SHADERS].filelen) / (int)sizeof(dshader_t);
    drawVertCount = LittleLong(header->lumps[LUMP_DRAWVERTS].filelen) / (int)sizeof(drawVert_t);
    drawIndexCount = LittleLong(header->lumps[LUMP_DRAWINDEXES].filelen) / (int)sizeof(int);
    surfaceCount = LittleLong(header->lumps[LUMP_SURFACES].filelen) / (int)sizeof(dsurface_t);

    FreeWorldMapData();
    s_worldMapAuditActive = qtrue;

    /* LUMP_FOGS — one dfog_t per fog volume. Resolve each fog's shader
     * into the pre-parsed shader map to recover (r,g,b,distance) from
     * the 'fogparms' directive. Later cycles thread each surface's
     * fogNum (index into this table) into Q3MetalWorldDrawCmd so the
     * Metal fragment shader can apply fog per-surface. */
    {
        const dfog_t *fogs = (const dfog_t *)((const byte *)header +
            LittleLong(header->lumps[LUMP_FOGS].fileofs));
        const dbrush_t *brushes = (const dbrush_t *)((const byte *)header +
            LittleLong(header->lumps[LUMP_BRUSHES].fileofs));
        const dbrushside_t *sides = (const dbrushside_t *)((const byte *)header +
            LittleLong(header->lumps[LUMP_BRUSHSIDES].fileofs));
        const dplane_t *planes = (const dplane_t *)((const byte *)header +
            LittleLong(header->lumps[LUMP_PLANES].fileofs));
        int fogBytes = LittleLong(header->lumps[LUMP_FOGS].filelen);
        int brushCount = LittleLong(header->lumps[LUMP_BRUSHES].filelen) / (int)sizeof(dbrush_t);
        int sideCount = LittleLong(header->lumps[LUMP_BRUSHSIDES].filelen) / (int)sizeof(dbrushside_t);
        int planeCount = LittleLong(header->lumps[LUMP_PLANES].filelen) / (int)sizeof(dplane_t);
        int fogCount = (fogBytes > 0) ? (fogBytes / (int)sizeof(dfog_t)) : 0;
        int fi;
        int withColor = 0;

        if (fogCount > METAL_MAX_WORLD_FOGS) fogCount = METAL_MAX_WORLD_FOGS;
        s_worldFogCount = fogCount;
        for (fi = 0; fi < fogCount; ++fi) {
            const metalShaderMap_t *fse;
            Q_strncpyz(s_worldFogs[fi].shaderName, fogs[fi].shader,
                       sizeof(s_worldFogs[fi].shaderName));
            s_worldFogs[fi].hasColor = qfalse;
            s_worldFogs[fi].color[0] = 0.0f;
            s_worldFogs[fi].color[1] = 0.0f;
            s_worldFogs[fi].color[2] = 0.0f;
            s_worldFogs[fi].distance = 0.0f;
            s_worldFogs[fi].tcScale = 0.0f;
            s_worldFogs[fi].hasSurface = qfalse;
            s_worldFogs[fi].surface[0] = 0.0f;
            s_worldFogs[fi].surface[1] = 0.0f;
            s_worldFogs[fi].surface[2] = 0.0f;
            s_worldFogs[fi].surface[3] = 0.0f;
            s_worldFogs[fi].hasBounds = qfalse;
            ClearBounds(s_worldFogs[fi].bounds[0], s_worldFogs[fi].bounds[1]);

            fse = ShaderMap_LookupEntry(fogs[fi].shader);
            if (fse != NULL && fse->hasFog) {
                float d = fse->fogDistance < 1.0f ? 1.0f : fse->fogDistance;
                int brushNum = LittleLong(fogs[fi].brushNum);
                int visibleSide = LittleLong(fogs[fi].visibleSide);
                int firstSide = -1;
                s_worldFogs[fi].hasColor = qtrue;
                s_worldFogs[fi].color[0] = fse->fogColor[0];
                s_worldFogs[fi].color[1] = fse->fogColor[1];
                s_worldFogs[fi].color[2] = fse->fogColor[2];
                s_worldFogs[fi].distance = fse->fogDistance;
                s_worldFogs[fi].tcScale = 1.0f / (d * 8.0f);
                if (brushNum >= 0 && brushNum < brushCount) {
                    firstSide = LittleLong(brushes[brushNum].firstSide);
                    if (firstSide >= 0 && firstSide + 5 < sideCount) {
                        int sideNum;
                        int planeNum;
                        const dplane_t *plane;
                        sideNum = firstSide + 0;
                        planeNum = LittleLong(sides[sideNum].planeNum);
                        if (planeNum >= 0 && planeNum < planeCount) {
                            plane = &planes[planeNum];
                            s_worldFogs[fi].bounds[0][0] = -LittleFloat(plane->dist);
                            sideNum = firstSide + 1;
                            planeNum = LittleLong(sides[sideNum].planeNum);
                            if (planeNum >= 0 && planeNum < planeCount) {
                                plane = &planes[planeNum];
                                s_worldFogs[fi].bounds[1][0] = LittleFloat(plane->dist);
                                sideNum = firstSide + 2;
                                planeNum = LittleLong(sides[sideNum].planeNum);
                                if (planeNum >= 0 && planeNum < planeCount) {
                                    plane = &planes[planeNum];
                                    s_worldFogs[fi].bounds[0][1] = -LittleFloat(plane->dist);
                                    sideNum = firstSide + 3;
                                    planeNum = LittleLong(sides[sideNum].planeNum);
                                    if (planeNum >= 0 && planeNum < planeCount) {
                                        plane = &planes[planeNum];
                                        s_worldFogs[fi].bounds[1][1] = LittleFloat(plane->dist);
                                        sideNum = firstSide + 4;
                                        planeNum = LittleLong(sides[sideNum].planeNum);
                                        if (planeNum >= 0 && planeNum < planeCount) {
                                            plane = &planes[planeNum];
                                            s_worldFogs[fi].bounds[0][2] = -LittleFloat(plane->dist);
                                            sideNum = firstSide + 5;
                                            planeNum = LittleLong(sides[sideNum].planeNum);
                                            if (planeNum >= 0 && planeNum < planeCount) {
                                                plane = &planes[planeNum];
                                                s_worldFogs[fi].bounds[1][2] = LittleFloat(plane->dist);
                                                s_worldFogs[fi].hasBounds = qtrue;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if (visibleSide != -1 && brushNum >= 0 && brushNum < brushCount) {
                    int sideNum = firstSide + visibleSide;
                    if (sideNum >= 0 && sideNum < sideCount) {
                        int planeNum = LittleLong(sides[sideNum].planeNum);
                        if (planeNum >= 0 && planeNum < planeCount) {
                            const dplane_t *plane = &planes[planeNum];
                            s_worldFogs[fi].hasSurface = qtrue;
                            s_worldFogs[fi].surface[0] = -LittleFloat(plane->normal[0]);
                            s_worldFogs[fi].surface[1] = -LittleFloat(plane->normal[1]);
                            s_worldFogs[fi].surface[2] = -LittleFloat(plane->normal[2]);
                            s_worldFogs[fi].surface[3] = -LittleFloat(plane->dist);
                        }
                    }
                }
                s_worldFogsPublic[fi].color[0] = fse->fogColor[0];
                s_worldFogsPublic[fi].color[1] = fse->fogColor[1];
                s_worldFogsPublic[fi].color[2] = fse->fogColor[2];
                s_worldFogsPublic[fi].distance = fse->fogDistance;
                s_worldFogsPublic[fi].tcScale = s_worldFogs[fi].tcScale;
                s_worldFogsPublic[fi].hasSurface = s_worldFogs[fi].hasSurface ? 1u : 0u;
                s_worldFogsPublic[fi].surface[0] = s_worldFogs[fi].surface[0];
                s_worldFogsPublic[fi].surface[1] = s_worldFogs[fi].surface[1];
                s_worldFogsPublic[fi].surface[2] = s_worldFogs[fi].surface[2];
                s_worldFogsPublic[fi].surface[3] = s_worldFogs[fi].surface[3];
                s_worldFogsPublic[fi].hasBounds = s_worldFogs[fi].hasBounds ? 1u : 0u;
                s_worldFogsPublic[fi].boundsMin[0] = s_worldFogs[fi].bounds[0][0];
                s_worldFogsPublic[fi].boundsMin[1] = s_worldFogs[fi].bounds[0][1];
                s_worldFogsPublic[fi].boundsMin[2] = s_worldFogs[fi].bounds[0][2];
                s_worldFogsPublic[fi].boundsMax[0] = s_worldFogs[fi].bounds[1][0];
                s_worldFogsPublic[fi].boundsMax[1] = s_worldFogs[fi].bounds[1][1];
                s_worldFogsPublic[fi].boundsMax[2] = s_worldFogs[fi].bounds[1][2];
                withColor += 1;
            }
            /* Unresolved volumes leave s_worldFogsPublic[fi] at the
             * zero-init state (distance==0), which the MSL fog branch
             * reads as "no fog". */
        }
        if (fogCount > 0) {
            ri.Printf(PRINT_ALL,
                "Metal world: %d fog volumes (%d with resolved fogparms)\n",
                fogCount, withColor);
            /* Task #19 diagnostic: per-volume load-site ground truth in
             * q3_diag.log — shader lookup result, resolved color/distance,
             * and the brush-derived AABB the ray-box pass will use. */
            for (fi = 0; fi < fogCount; ++fi) {
                MetalTelemetryPrintf("metal_fog", PRINT_ALL,
                    "[Q3-FOG] volume#%d shader='%s' resolved=%d color=(%.3f,%.3f,%.3f) dist=%.0f "
                    "hasBounds=%d bounds=(%.0f,%.0f,%.0f)-(%.0f,%.0f,%.0f) hasSurface=%d\n",
                    fi, s_worldFogs[fi].shaderName,
                    s_worldFogs[fi].hasColor ? 1 : 0,
                    s_worldFogs[fi].color[0], s_worldFogs[fi].color[1], s_worldFogs[fi].color[2],
                    s_worldFogs[fi].distance,
                    s_worldFogs[fi].hasBounds ? 1 : 0,
                    s_worldFogs[fi].bounds[0][0], s_worldFogs[fi].bounds[0][1], s_worldFogs[fi].bounds[0][2],
                    s_worldFogs[fi].bounds[1][0], s_worldFogs[fi].bounds[1][1], s_worldFogs[fi].bounds[1][2],
                    s_worldFogs[fi].hasSurface ? 1 : 0);
            }
        }
    }

    for (i = 0; i < surfaceCount; ++i) {
        const dsurface_t *surface = &surfaces[i];
        int surfaceType = LittleLong(surface->surfaceType);
        int patchWidth;
        int patchHeight;
        int shaderNum;
        int drawMultiplier = 1;

        /* MST_FLARE surfaces carry no triangles — they're pure light
         * points. Harvest origin/color into s_worldFlares and continue;
         * IsSupportedWorldSurface below would otherwise reject them. */
        if (surfaceType == MST_FLARE) {
            if (s_worldFlareCount < Q3_METAL_MAX_FLARES) {
                Q3MetalFlare *fl = &s_worldFlares[s_worldFlareCount++];
                fl->origin[0] = LittleFloat(surface->lightmapOrigin[0]);
                fl->origin[1] = LittleFloat(surface->lightmapOrigin[1]);
                fl->origin[2] = LittleFloat(surface->lightmapOrigin[2]);
                fl->color[0] = LittleFloat(surface->lightmapVecs[0][0]);
                fl->color[1] = LittleFloat(surface->lightmapVecs[0][1]);
                fl->color[2] = LittleFloat(surface->lightmapVecs[0][2]);
            }
            continue;
        }

        if (!IsSupportedWorldSurface(surface, drawVertCount, drawIndexCount)) {
            continue;
        }

        shaderNum = LittleLong(surface->shaderNum);
        if (shaderNum < 0 || shaderNum >= shaderCount) {
            ri.Printf(PRINT_WARNING, "Metal world: skipping surface %d with invalid shader %d in '%s'\n", i, shaderNum, name);
            continue;
        }
        if (!IsDrawableWorldShader(&shaders[shaderNum])) {
            skippedNoDrawSurfaces += 1;
            continue;
        }
        {
            const metalShaderMap_t *_fe = ShaderMap_LookupEntry(shaders[shaderNum].shader);
            if (_fe != NULL && _fe->hasFog) {
                int _fogNum = LittleLong(surface->fogNum);
                if (_fogNum < 0 || _fogNum >= s_worldFogCount ||
                    !s_worldFogs[_fogNum].hasColor) {
                    skippedNoDrawSurfaces += 1;
                    continue;
                }
                drawMultiplier = 1;
            } else {
                int _fogNum = LittleLong(surface->fogNum);
                if (_fe != NULL && _fe->stageCount > 1) {
                    drawMultiplier = _fe->stageCount;
                }
                if (_fogNum >= 0 && _fogNum < s_worldFogCount &&
                    s_worldFogs[_fogNum].hasColor) {
                    drawMultiplier += 1;
                }
                /* Reserve one extra draw slot for the implicit-lightmap
                 * pass that the emission loop may inject when the shader
                 * has no explicit `map $lightmap` stage. Conservatively
                 * reserved unconditionally so the s_world.draws[]
                 * allocator never under-sizes — overhead is bounded
                 * (a few KB) and avoids a memory-corruption crash from
                 * drawCursor++ exceeding the malloc'd extent. */
                if (shaderShouldInjectImplicitLightmap(_fe)) {
                    drawMultiplier += 1;
                }
            }
        }

        if (surfaceType == MST_PATCH) {
            patchWidth = LittleLong(surface->patchWidth);
            patchHeight = LittleLong(surface->patchHeight);
            totalVertices += (uint32_t)((patchWidth - 1) / 2) * (uint32_t)((patchHeight - 1) / 2) *
                             (patchSubdivisions + 1) * (patchSubdivisions + 1);
            totalIndices += (uint32_t)((patchWidth - 1) / 2) * (uint32_t)((patchHeight - 1) / 2) *
                            patchSubdivisions * patchSubdivisions * 6;
            totalDraws += (uint32_t)((patchWidth - 1) / 2) *
                          (uint32_t)((patchHeight - 1) / 2) *
                          (uint32_t)drawMultiplier;
            patchDraws += (uint32_t)((patchWidth - 1) / 2) * (uint32_t)((patchHeight - 1) / 2);
        } else {
            int numVerts = LittleLong(surface->numVerts);
            int numIndexes = LittleLong(surface->numIndexes);

            if (numIndexes % 3) {
                numIndexes -= numIndexes % 3;
            }
            totalVertices += (uint32_t)numVerts;
            totalIndices += (uint32_t)numIndexes;
            totalDraws += (uint32_t)drawMultiplier;

            if (surfaceType == MST_PLANAR) {
                planarDraws += 1;
            } else if (surfaceType == MST_TRIANGLE_SOUP) {
                triSoupDraws += 1;
            }
        }
    }

    if (totalVertices == 0 || totalIndices == 0 || totalDraws == 0) {
        ri.Printf(PRINT_WARNING, "Metal world: no drawable BSP surfaces found in '%s'\n", name);
        ri.FS_FreeFile(fileBuffer);
        return qfalse;
    }

    LoadWorldLightmaps(header, name);

    /* Load the lightgrid (LUMP_LIGHTGRID). World model is model 0 in
     * LUMP_MODELS — its mins/maxs define the grid bounds. */
    {
        const dmodel_t *models = (const dmodel_t *)((const byte *)fileBuffer +
                                                    LittleLong(header->lumps[LUMP_MODELS].fileofs));
        int modelLen = LittleLong(header->lumps[LUMP_MODELS].filelen);
        if (modelLen >= (int)sizeof(dmodel_t)) {
            int modelCount = modelLen / (int)sizeof(dmodel_t);
            int mi;
            LoadLightgrid(header, &models[0]);
            s_world.inlineModels = ri.Malloc(modelCount * sizeof(*s_world.inlineModels));
            if (s_world.inlineModels != NULL) {
                Com_Memset(s_world.inlineModels, 0, modelCount * sizeof(*s_world.inlineModels));
                s_world.inlineModelCount = modelCount;
                for (mi = 0; mi < modelCount; ++mi) {
                    int axis;
                    for (axis = 0; axis < 3; ++axis) {
                        s_world.inlineModels[mi].mins[axis] = LittleFloat(models[mi].mins[axis]);
                        s_world.inlineModels[mi].maxs[axis] = LittleFloat(models[mi].maxs[axis]);
                    }
                    s_world.inlineModels[mi].firstSurface = LittleLong(models[mi].firstSurface);
                    s_world.inlineModels[mi].numSurfaces = LittleLong(models[mi].numSurfaces);
                }
            }
        }
    }

    s_world.vertices = ri.Malloc(totalVertices * sizeof(*s_world.vertices));
    s_world.indices = ri.Malloc(totalIndices * sizeof(*s_world.indices));
    s_world.draws = ri.Malloc(totalDraws * sizeof(*s_world.draws));
    s_world.visibleDraws = ri.Malloc(totalDraws * sizeof(*s_world.visibleDraws));
    s_world.probeDraws = ri.Malloc(totalDraws * sizeof(*s_world.probeDraws));
    s_world.probeDrawStamps = ri.Malloc(totalDraws * sizeof(*s_world.probeDrawStamps));
    s_world.visibleDrawCapacity = totalDraws;
    s_world.visibleDrawCount = 0;
    s_world.visibleDrawsValid = qfalse;
    s_world.probeDrawCapacity = totalDraws;
    s_world.probeDrawCount = 0;
    s_world.probeDrawStamp = 0;
    s_world.surfaceDrawRanges = ri.Malloc(surfaceCount * sizeof(*s_world.surfaceDrawRanges));
    s_world.surfaceDrawRangeCount = surfaceCount;
    s_world.lastViewCluster = -9999;
    s_world.animShaderSlots = ri.Malloc(totalDraws * sizeof(*s_world.animShaderSlots));
    s_world.animatedDrawCount = 0;
    if (s_world.surfaceDrawRanges != NULL) {
        Com_Memset(s_world.surfaceDrawRanges, 0, surfaceCount * sizeof(*s_world.surfaceDrawRanges));
    }
    if (s_world.animShaderSlots != NULL) {
        uint32_t _i;
        for (_i = 0; _i < totalDraws; ++_i) s_world.animShaderSlots[_i] = -1;
    }
    if (s_world.probeDrawStamps != NULL) {
        Com_Memset(s_world.probeDrawStamps, 0, totalDraws * sizeof(*s_world.probeDrawStamps));
    }
    if (s_world.vertices == NULL || s_world.indices == NULL ||
        s_world.draws == NULL || s_world.visibleDraws == NULL ||
        s_world.probeDraws == NULL || s_world.probeDrawStamps == NULL ||
        s_world.surfaceDrawRanges == NULL) {
        ri.Printf(PRINT_WARNING, "Metal world: allocation failed for '%s'\n", name);
        FreeWorldMapData();
        ri.FS_FreeFile(fileBuffer);
        return qfalse;
    }

    for (i = 0; i < surfaceCount; ++i) {
        const dsurface_t *surface = &surfaces[i];
        int surfaceType = LittleLong(surface->surfaceType);
        int firstVert;
        int numVerts;
        int firstIndex;
        int numIndexes;
        int patchWidth;
        int patchHeight;
        int shaderNum;
        uint32_t baseVertex;
        qhandle_t textureHandle;
        qhandle_t lightmapHandle;
        qhandle_t skyOverrideTexture;
        int lightmapNum;
        qboolean hasLightmap;
        uint32_t worldFlags;
        uint32_t fogIndex;
        uint32_t surfaceFirstDraw;
        int surfFogNum;
        int j;

        if (!IsSupportedWorldSurface(surface, drawVertCount, drawIndexCount)) {
            continue;
        }

        firstVert = LittleLong(surface->firstVert);
        numVerts = LittleLong(surface->numVerts);
        firstIndex = LittleLong(surface->firstIndex);
        numIndexes = LittleLong(surface->numIndexes);
        shaderNum = LittleLong(surface->shaderNum);
        lightmapNum = LittleLong(surface->lightmapNum);
        hasLightmap = qfalse;
        skyOverrideTexture = 0;

        if (shaderNum < 0 || shaderNum >= shaderCount) {
            continue;
        }
        if (!IsDrawableWorldShader(&shaders[shaderNum])) {
            continue;
        }
        if (IsSkyShaderName(shaders[shaderNum].shader)) {
            qhandle_t skyFace = 0;
            if (numVerts > 0) {
                float nx = 0, ny = 0, nz = 0;
                int nSample = numVerts < 4 ? numVerts : 4;
                int vi;
                for (vi = 0; vi < nSample; ++vi) {
                    const drawVert_t *dv = &drawVerts[firstVert + vi];
                    nx += dv->normal[0];
                    ny += dv->normal[1];
                    nz += dv->normal[2];
                }
                skyFace = GetSkyFaceTextureForSurface(shaders[shaderNum].shader, nx, ny, nz);
            }
            if (skyFace != 0) {
                skyOverrideTexture = skyFace;
                textureHandle = skyFace;
            } else {
                textureHandle = 0;
            }
            skyDraws += 1;
        } else {
            textureHandle = 0;
        }

        s_pendingAnimSlot = ShaderMap_FindAnimatedSlot(shaders[shaderNum].shader);
        lightmapHandle = EnsureWhiteTexture();
        worldFlags = defaultWorldFlags;
        /* Pull the fog volume the BSP assigned to this surface. -1 or
         * out-of-range values map to Q3_METAL_NO_FOG so the Swift/MSL
         * side can branch cheaply without an extra bool. */
        surfFogNum = LittleLong(surface->fogNum);
        if (surfFogNum < 0 || surfFogNum >= s_worldFogCount ||
            !s_worldFogs[surfFogNum].hasColor) {
            fogIndex = Q3_METAL_NO_FOG;
        } else {
            fogIndex = (uint32_t)surfFogNum;
        }
        {
            const metalShaderMap_t *_fe = ShaderMap_LookupEntry(shaders[shaderNum].shader);
            if (_fe != NULL && _fe->hasFog &&
                fogIndex == Q3_METAL_NO_FOG) {
                continue;
            }
        }
        surfaceFirstDraw = drawCursor;
        if (!IsSkyShaderName(shaders[shaderNum].shader) &&
            lightmapNum >= 0 && lightmapNum < s_worldLightmapCount) {
            lightmapHandle = s_worldLightmapHandles[lightmapNum];
            hasLightmap = qtrue;
        }
        if (IsSkyShaderName(shaders[shaderNum].shader)) {
            worldFlags |= Q3_METAL_WORLD_DRAWFLAG_SKY;
        }
        /* STEP 7: propagate portal flag into the draw command so renderer
         * consumers don't have to re-infer it per frame. The parser has
         * already captured 'portal' on entry->isPortal. */
        {
            const metalShaderMap_t *_pe = ShaderMap_LookupEntry(shaders[shaderNum].shader);
            if (_pe != NULL && _pe->isPortal) {
                worldFlags |= Q3_METAL_WORLD_DRAWFLAG_PORTAL;
            }
            /* flareShader directive: emit a flare billboard at the surface
             * centroid. Skip patches (MST_PATCH) — their vertex layout
             * isn't the flat strip we'd average naively. Planar + trisoup
             * surfaces cover the stock case (lamp brushes, glow panels). */
            if (_pe != NULL && _pe->hasFlare && surfaceType != MST_PATCH &&
                s_worldFlareCount < Q3_METAL_MAX_FLARES) {
                float cx = 0.0f, cy = 0.0f, cz = 0.0f;
                int sampleCount = numVerts < 8 ? numVerts : 8;
                int si;
                for (si = 0; si < sampleCount; ++si) {
                    const drawVert_t *dv = &drawVerts[firstVert + si];
                    cx += dv->xyz[0];
                    cy += dv->xyz[1];
                    cz += dv->xyz[2];
                }
                if (sampleCount > 0) {
                    Q3MetalFlare *fl = &s_worldFlares[s_worldFlareCount++];
                    fl->origin[0] = cx / (float)sampleCount;
                    fl->origin[1] = cy / (float)sampleCount;
                    fl->origin[2] = cz / (float)sampleCount;
                    fl->color[0] = 1.0f;
                    fl->color[1] = 1.0f;
                    fl->color[2] = 1.0f;
                }
            }
        }

        if (surfaceType == MST_PATCH) {
            int patchX;
            int patchY;
            uint32_t firstIndexForDraw;

            patchWidth = LittleLong(surface->patchWidth);
            patchHeight = LittleLong(surface->patchHeight);
            firstIndexForDraw = indexCursor;

            for (patchY = 0; patchY < patchHeight - 1; patchY += 2) {
                for (patchX = 0; patchX < patchWidth - 1; patchX += 2) {
                    drawVert_t control[3][3];
                    int stepY;

                    for (j = 0; j < 3; ++j) {
                        int k;
                        for (k = 0; k < 3; ++k) {
                            control[j][k] = drawVerts[firstVert + (patchY + j) * patchWidth + (patchX + k)];
                        }
                    }

                    baseVertex = vertexCursor;

                    for (stepY = 0; stepY <= patchSubdivisions; ++stepY) {
                        float v = (float)stepY / (float)patchSubdivisions;
                        drawVert_t row[3];
                        int stepX;

                        for (j = 0; j < 3; ++j) {
                            EvalQuadraticDrawVert(&control[0][j], &control[1][j], &control[2][j], v, &row[j]);
                        }

                        for (stepX = 0; stepX <= patchSubdivisions; ++stepX) {
                            float u = (float)stepX / (float)patchSubdivisions;
                            drawVert_t evaluated;
                            EvalQuadraticDrawVert(&row[0], &row[1], &row[2], u, &evaluated);
                            EmitWorldVertex(&s_world.vertices[vertexCursor++], &evaluated);
                        }
                    }

                    for (stepY = 0; stepY < patchSubdivisions; ++stepY) {
                        int stepX;
                        for (stepX = 0; stepX < patchSubdivisions; ++stepX) {
                            uint32_t row0 = baseVertex + (uint32_t)stepY * (patchSubdivisions + 1);
                            uint32_t row1 = row0 + (patchSubdivisions + 1);
                            uint32_t i0 = row0 + (uint32_t)stepX;
                            uint32_t i1 = i0 + 1;
                            uint32_t i2 = row1 + (uint32_t)stepX;
                            uint32_t i3 = i2 + 1;
                            s_world.indices[indexCursor++] = i0;
                            s_world.indices[indexCursor++] = i2;
                            s_world.indices[indexCursor++] = i1;
                            s_world.indices[indexCursor++] = i1;
                            s_world.indices[indexCursor++] = i2;
                            s_world.indices[indexCursor++] = i3;
                        }
                    }
                }
            }

            if (indexCursor > firstIndexForDraw) {
                MetalWorldEmitSurfaceStages(shaders[shaderNum].shader,
                                            lightmapHandle,
                                            skyOverrideTexture,
                                            hasLightmap,
                                            worldFlags,
                                            fogIndex,
                                            firstIndexForDraw,
                                            indexCursor - firstIndexForDraw,
                                            &drawCursor);
            }
            MetalWorldSetSurfaceDrawRange(i, surfaceFirstDraw, drawCursor);
            EmitQ3SurfaceProbe(name, i, shaders[shaderNum].shader,
                               surfaceFirstDraw, drawCursor, worldFlags,
                               lightmapHandle, hasLightmap, fogIndex);
            continue;
        }


        if (numIndexes % 3) {
            numIndexes -= numIndexes % 3;
        }

        baseVertex = vertexCursor;
        s_world.draws[drawCursor].firstIndex = indexCursor;

        for (j = 0; j < numVerts; ++j) {
            EmitWorldVertex(&s_world.vertices[vertexCursor++], &drawVerts[firstVert + j]);
        }

        for (j = 0; j < numIndexes; ++j) {
            int localIndex = LittleLong(drawIndexes[firstIndex + j]);
            if (localIndex < 0 || localIndex >= numVerts) {
                s_world.indices[indexCursor++] = baseVertex;
                continue;
            }
            s_world.indices[indexCursor++] = baseVertex + (uint32_t)localIndex;
        }

        {
            uint32_t firstIndexForDraw = s_world.draws[drawCursor].firstIndex;
            uint32_t indexCountForDraw = indexCursor - firstIndexForDraw;
            if (indexCountForDraw > 0) {
                MetalWorldEmitSurfaceStages(shaders[shaderNum].shader,
                                            lightmapHandle,
                                            skyOverrideTexture,
                                            hasLightmap,
                                            worldFlags,
                                            fogIndex,
                                            firstIndexForDraw,
                                            indexCountForDraw,
                                            &drawCursor);
            }
        }
        MetalWorldSetSurfaceDrawRange(i, surfaceFirstDraw, drawCursor);
        EmitQ3SurfaceProbe(name, i, shaders[shaderNum].shader,
                           surfaceFirstDraw, drawCursor, worldFlags,
                           lightmapHandle, hasLightmap, fogIndex);
    }

	    s_world.loaded = qtrue;
    s_world.generation += 1;
    s_world.vertexCount = vertexCursor;
    s_world.indexCount = indexCursor;
    s_world.drawCount = drawCursor;
    Q_strncpyz(s_world.name, name, sizeof(s_world.name));

    /* All BSP models share these source buffers. PVS traversal normally
     * visits model 0 only, but RT consumes every index, so explicitly retain
     * ownership of inline-model surfaces across all their shader-stage draws.
     * The entity path still needs their original indices/UVs for each pose. */
    {
        int mi;
        uint32_t inlineDraws = 0;
        for (mi = 1; mi < s_world.inlineModelCount; ++mi) {
            const metalInlineModel_t *model = &s_world.inlineModels[mi];
            int si;
            for (si = 0; si < model->numSurfaces; ++si) {
                int surface = model->firstSurface + si;
                Q3MetalSurfaceDrawRange range;
                uint32_t di;
                if (surface < 0 || surface >= s_world.surfaceDrawRangeCount) continue;
                range = s_world.surfaceDrawRanges[surface];
                for (di = range.firstDraw; di < s_world.drawCount && di - range.firstDraw < range.drawCount; ++di) {
                    if ((s_world.draws[di].flags & Q3_METAL_WORLD_DRAWFLAG_INLINE_MODEL) == 0) inlineDraws++;
                    s_world.draws[di].flags |= Q3_METAL_WORLD_DRAWFLAG_INLINE_MODEL;
                }
            }
        }
        ri.Printf(PRINT_ALL, "[Q3-BMODEL-OWNERSHIP] inlineDraws=%u models=%d\n",
                  inlineDraws, s_world.inlineModelCount > 0 ? s_world.inlineModelCount - 1 : 0);
    }

    {
        uint32_t di;
        uint32_t fogOnlyDraws = 0;
        uint32_t fogVolumeDraws = 0;
        for (di = 0; di < s_world.drawCount; ++di) {
            if ((s_world.draws[di].flags & Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY) != 0) {
                fogOnlyDraws += 1;
                if ((s_world.draws[di].flags & Q3_METAL_WORLD_DRAWFLAG_FOG_OVERLAY) != 0) {
                    fogVolumeDraws += 1;
                }
            }
        }
        if (fogOnlyDraws > 0) {
            ri.Printf(PRINT_ALL,
                      "Metal world: %u fog pass draws (%u fog-volume surfaces)\n",
                      fogOnlyDraws, fogVolumeDraws);
        }
    }

    /* Post-load: bake per-quad center into autospriteCenter for every
     * vertex that belongs to an autosprite-flagged draw. Q3 emits
     * autosprite surfaces as N quads of 4 verts each, indexed as
     * (i*4+0, i*4+1, i*4+2, i*4+0, i*4+2, i*4+3). The 4 corners share
     * a center; the vertex shader uses that center + `cameraRight/Up`
     * to emit a camera-aligned billboard. Mirrors ioq3
     * RB_AutospriteDeform's per-quad center step (tr_shade_calc.c).
     *
     * Only fires for AUTOSPRITE / AUTOSPRITE2 draws — non-autosprite
     * vertices stay zero (vertex shader detects via length(center)≈0). */
    {
        uint32_t di;
        for (di = 0; di < s_world.drawCount; ++di) {
            const Q3MetalWorldDrawCmd *d = &s_world.draws[di];
            if ((d->flags & (Q3_METAL_WORLD_DRAWFLAG_AUTOSPRITE
                           | Q3_METAL_WORLD_DRAWFLAG_AUTOSPRITE2)) == 0) {
                continue;
            }
            /* Walk the index buffer in 6-index quad chunks. q3map2
             * emits autosprite quads as exactly two triangles sharing
             * indices (i, i+1, i+2, i, i+2, i+3). Group every 6
             * contiguous indices, dedup to the 4 unique vertex
             * indices, average their positions. */
            uint32_t firstIdx = d->firstIndex;
            uint32_t idxCount = d->indexCount;
            if (idxCount < 6 || (idxCount % 6) != 0) continue;
            for (uint32_t q = 0; q < idxCount; q += 6) {
                /* Six index slots → four unique verts. Use a sorted
                 * dedup so we don't double-count. */
                uint32_t idxs[6];
                for (int k = 0; k < 6; ++k) idxs[k] = s_world.indices[firstIdx + q + k];
                uint32_t uniq[4]; int nUniq = 0;
                for (int k = 0; k < 6 && nUniq < 4; ++k) {
                    int seen = 0;
                    for (int u = 0; u < nUniq; ++u) {
                        if (uniq[u] == idxs[k]) { seen = 1; break; }
                    }
                    if (!seen) uniq[nUniq++] = idxs[k];
                }
                if (nUniq != 4) continue;
                float cx = 0.0f, cy = 0.0f, cz = 0.0f;
                for (int u = 0; u < 4; ++u) {
                    cx += s_world.vertices[uniq[u]].position[0];
                    cy += s_world.vertices[uniq[u]].position[1];
                    cz += s_world.vertices[uniq[u]].position[2];
                }
                cx *= 0.25f; cy *= 0.25f; cz *= 0.25f;
                for (int u = 0; u < 4; ++u) {
                    s_world.vertices[uniq[u]].autospriteCenter[0] = cx;
                    s_world.vertices[uniq[u]].autospriteCenter[1] = cy;
                    s_world.vertices[uniq[u]].autospriteCenter[2] = cz;
                    s_world.vertices[uniq[u]].autospriteCenter[3] = 0.0f;
                }
                /* For autoSprite2 only, also bake the long-axis direction.
                 * Mirrors ioq3 RB_Autosprite2Deform: find the two shortest
                 * of the 6 candidate edges among 4 corners; long axis is
                 * the unit vector from midpoint(short1) → midpoint(short2).
                 * Independent of perimeter order, so robust to any q3map2
                 * quad emission convention. */
                if ((d->flags & Q3_METAL_WORLD_DRAWFLAG_AUTOSPRITE2) != 0) {
                    static const int edgePairs[6][2] = {
                        {0,1},{0,2},{0,3},{1,2},{1,3},{2,3}
                    };
                    float lenSq[6];
                    for (int e = 0; e < 6; ++e) {
                        const float *p1 = s_world.vertices[uniq[edgePairs[e][0]]].position;
                        const float *p2 = s_world.vertices[uniq[edgePairs[e][1]]].position;
                        float dx = p1[0] - p2[0];
                        float dy = p1[1] - p2[1];
                        float dz = p1[2] - p2[2];
                        lenSq[e] = dx*dx + dy*dy + dz*dz;
                    }
                    int s1 = 0, s2 = 0;
                    float l1 = 1e30f, l2 = 1e30f;
                    for (int e = 0; e < 6; ++e) {
                        if (lenSq[e] < l1) {
                            l2 = l1; s2 = s1;
                            l1 = lenSq[e]; s1 = e;
                        } else if (lenSq[e] < l2) {
                            l2 = lenSq[e]; s2 = e;
                        }
                    }
                    const float *a1 = s_world.vertices[uniq[edgePairs[s1][0]]].position;
                    const float *b1 = s_world.vertices[uniq[edgePairs[s1][1]]].position;
                    const float *a2 = s_world.vertices[uniq[edgePairs[s2][0]]].position;
                    const float *b2 = s_world.vertices[uniq[edgePairs[s2][1]]].position;
                    float m1x = 0.5f * (a1[0] + b1[0]);
                    float m1y = 0.5f * (a1[1] + b1[1]);
                    float m1z = 0.5f * (a1[2] + b1[2]);
                    float m2x = 0.5f * (a2[0] + b2[0]);
                    float m2y = 0.5f * (a2[1] + b2[1]);
                    float m2z = 0.5f * (a2[2] + b2[2]);
                    float ax = m2x - m1x;
                    float ay = m2y - m1y;
                    float az = m2z - m1z;
                    float alen = sqrtf(ax*ax + ay*ay + az*az);
                    if (alen > 1e-4f) {
                        float inv = 1.0f / alen;
                        ax *= inv; ay *= inv; az *= inv;
                        for (int u = 0; u < 4; ++u) {
                            s_world.vertices[uniq[u]].autospriteLongAxis[0] = ax;
                            s_world.vertices[uniq[u]].autospriteLongAxis[1] = ay;
                            s_world.vertices[uniq[u]].autospriteLongAxis[2] = az;
                            s_world.vertices[uniq[u]].autospriteLongAxis[3] = 0.0f;
                        }
                    }
                }
            }
        }
    }

    /* Parallel BSP tree for R_MarkFragments — additive, does not touch
     * the Metal draw pipeline above. */
    BspLoad(header, (const byte *)fileBuffer,
            surfaces, surfaceCount,
            drawVerts, drawVertCount,
            drawIndexes, drawIndexCount);

    ri.Printf(PRINT_ALL,
              "[BSP-GEOMETRY] patchSegments=%d patchBlocks=%u patchTriangles=%u curveError=%.3f\n",
              patchSubdivisions, patchDraws,
              patchDraws * (uint32_t)patchSubdivisions * (uint32_t)patchSubdivisions * 2,
              r_subdivisions_bsp ? r_subdivisions_bsp->value : 1.0f);

    /* Resolve the flare billboard texture once per map. The canonical Q3
     * shader is 'flareShader' mapped to gfx/misc/flare. If the texture is
     * missing we fall back to white — Swift will skip flare rendering when
     * the handle is 0. */
    if (s_worldFlareCount > 0) {
        s_flareTextureHandle = (uint32_t)RegisterTexture("gfx/misc/flare");
    }

    ri.Printf(PRINT_ALL,
              "Metal world: loaded '%s' with %u verts, %u indices, %u draws (%u planar, %u patch, %u trisoup, %u sky, %d flares)\n",
              name, s_world.vertexCount, s_world.indexCount, s_world.drawCount,
              planarDraws, patchDraws, triSoupDraws, skyDraws, s_worldFlareCount);
    Q3_FileLogf("[Q3] Metal world: loaded '%s' verts=%u indices=%u draws=%u (cap=%d) planar=%u patch=%u trisoup=%u sky=%u flares=%d",
                name, s_world.vertexCount, s_world.indexCount, s_world.drawCount,
                Q3_METAL_MAX_DRAWS,
                planarDraws, patchDraws, triSoupDraws, skyDraws, s_worldFlareCount);
    if (s_world.drawCount >= Q3_METAL_MAX_DRAWS) {
        Q3_FileLogf("[Q3] Metal world: WARNING drawCount=%u >= cap=%d — surfaces past cap may corrupt or drop",
                    s_world.drawCount, Q3_METAL_MAX_DRAWS);
    }
    if (skippedNoDrawSurfaces > 0) {
        ri.Printf(PRINT_ALL, "Metal world: skipped %u nodraw surfaces in '%s'\n", skippedNoDrawSurfaces, name);
    }

    ri.FS_FreeFile(fileBuffer);
    return qtrue;
}

static void RE_Shutdown(refShutdownCode_t code) {
    FreeEntitySceneData();
    FreeModelData();
    FreeWorldMapData();
    ri.Printf(PRINT_ALL, "RE_Shutdown: Metal stub\n");
}

/*
 * Minimal Q3 shader parser.
 *
 * Many MD3 surfaces reference shader names (e.g. "models/powerups/health/red_sphere")
 * whose actual texture lives under a different path (e.g. "textures/effects/envmapgold2.tga")
 * via a .shader script. Without resolving this, the stub falls back to a white texture
 * for any model that uses the shader system. We walk every .shader file under scripts/, extract
 * the first stage's first map directive, and hash shader_name -> texture_path.
 * RegisterTexture consults this table as a fallback when direct path load fails.
 *
 * Ignored: tcGen environment, animMap frame sequencing, blendFunc, tcMod — bind
 * at least one plausible texture so the geometry is visible instead of white.
 */
/* Sky face enumeration. Order matches Q3 convention. */
#define METAL_SKY_FACE_UP 0
#define METAL_SKY_FACE_DN 1
#define METAL_SKY_FACE_FT 2  /* +X */
#define METAL_SKY_FACE_BK 3  /* -X */
#define METAL_SKY_FACE_LF 4  /* +Y */
#define METAL_SKY_FACE_RT 5  /* -Y */
static metalShaderMap_t s_shaderMap[MAX_SHADER_MAP_ENTRIES];
static int s_shaderMapCount = 0;
static qboolean s_shaderMapLoaded = qfalse;

/* Strip a trailing image extension (.tga/.jpg/.jpeg/.png/.pcx). Caller
 * supplies out buffer. Returns qtrue if an extension was stripped. */
static qboolean StripImageExt(const char *name, char *out, size_t outSize) {
    size_t len;
    const char *dot;
    if (name == NULL || out == NULL || outSize == 0) return qfalse;
    Q_strncpyz(out, name, outSize);
    len = strlen(out);
    dot = strrchr(out, '.');
    if (dot == NULL) return qfalse;
    /* Only strip if extension looks like an image (4-5 chars incl. dot). */
    if (strlen(dot) > 5) return qfalse;
    {
        const char *exts[] = { ".tga", ".jpg", ".jpeg", ".png", ".pcx", NULL };
        int i;
        for (i = 0; exts[i]; ++i) {
            if (!Q_stricmp(dot, exts[i])) {
                out[dot - out] = '\0';
                (void)len;
                return qtrue;
            }
        }
    }
    return qfalse;
}

static const metalShaderMap_t *ShaderMap_LookupEntry(const char *name) {
    int i;
    char stripped[MAX_QPATH];
    if (name == NULL || name[0] == '\0') return NULL;
    for (i = 0; i < s_shaderMapCount; ++i) {
        if (!Q_stricmp(s_shaderMap[i].shaderName, name)) {
            return &s_shaderMap[i];
        }
    }
    /* Fall back: MD3s often embed shader names with an image extension
     * (models/.../red_sphere.tga) while .shader scripts define the same
     * material without one. Retry with the extension stripped. */
    if (StripImageExt(name, stripped, sizeof(stripped))) {
        for (i = 0; i < s_shaderMapCount; ++i) {
            if (!Q_stricmp(s_shaderMap[i].shaderName, stripped)) {
                return &s_shaderMap[i];
            }
        }
    }
    return NULL;
}

static const char *ShaderMap_Lookup(const char *name) {
    const metalShaderMap_t *e = ShaderMap_LookupEntry(name);
    return e ? e->mapPath : NULL;
}

/* If the shader referenced by `name` is animated, return the current frame's
 * registered texture handle (lazily registering the frame on first hit).
 * Returns 0 for non-animated shaders so the caller falls through to the
 * normal lookup path.
 *
 * IMPORTANT: exact-name match only. Extension-stripped fallback would
 * recurse: a frame path like 'textures/sfx/flame1.tga' could strip to
 * 'textures/sfx/flame1', match a shader whose animMap lists flame1.tga
 * as a frame, and re-enter RegisterTexture for the same file until the
 * iOS watchdog SIGKILLs. */
static qhandle_t ShaderMap_ResolveCurrentFrame(const char *name) {
    int i;
    int slot = -1;
    const metalShaderMap_t *entry = NULL;
    float fps;
    int frameIdx;
    static qboolean s_resolving = qfalse;

    if (name == NULL || name[0] == '\0') return 0;
    /* Re-entry guard: if a frame's own registration somehow ends up in
     * this function, break the cycle. Belt-and-suspenders with the
     * exact-name-only policy above. */
    if (s_resolving) return 0;

    for (i = 0; i < s_shaderMapCount; ++i) {
        if (!Q_stricmp(s_shaderMap[i].shaderName, name)) {
            entry = &s_shaderMap[i];
            slot = i;
            break;
        }
    }
    if (entry == NULL || entry->animFrameCount <= 0) {
        return 0;
    }
    fps = (entry->animFps > 0.0f) ? entry->animFps : 8.0f;
    frameIdx = (int)(Q3MetalRenderer_DiagnosticShaderTime((float)cls.realtime * 0.001f) * fps) % entry->animFrameCount;
    if (frameIdx < 0) frameIdx = 0;
    if (s_shaderMap[slot].animTextures[frameIdx] == 0) {
        s_resolving = qtrue;
        s_shaderMap[slot].animTextures[frameIdx] =
            RegisterTexture(s_shaderMap[slot].animFrames[frameIdx]);
        s_resolving = qfalse;
    }
    return s_shaderMap[slot].animTextures[frameIdx];
}

/* Exact-match slot lookup used when tagging world draws at map-load
 * for per-frame retargeting. Returns -1 if not animated. */
static int ShaderMap_FindAnimatedSlot(const char *name) {
    int i, s;
    if (name == NULL || name[0] == '\0') return -1;
    for (i = 0; i < s_shaderMapCount; ++i) {
        if (!Q_stricmp(s_shaderMap[i].shaderName, name)) {
            if (s_shaderMap[i].animFrameCount > 0) return i;
            for (s = 0; s < s_shaderMap[i].stageCount; ++s) {
                if (s_shaderMap[i].stages[s].animFrameCount > 0) return i;
            }
        }
    }
    return -1;
}

/* Returns the tcMod scroll (s, t) values parsed from the first stage
 * of the named shader, or (0, 0) if unknown / absent. */
/* Q3 skybox support. Resolves one of six face textures for a sky
 * shader based on the surface's dominant normal direction. Returns 0
 * if the named shader has no skyparms directive; caller falls back
 * to the legacy fake sky. Lazily registers each face texture. */
static qhandle_t GetSkyFaceTextureForSurface(const char *shaderName,
                                             float nx, float ny, float nz) {
    static const char *kSuffixes[6] = { "_up", "_dn", "_ft", "_bk", "_lf", "_rt" };
    metalShaderMap_t *entry = NULL;
    int i, faceIdx;
    float ax, ay, az;
    char path[MAX_QPATH];
    if (shaderName == NULL || shaderName[0] == '\0') return 0;

    for (i = 0; i < s_shaderMapCount; ++i) {
        if (!Q_stricmp(s_shaderMap[i].shaderName, shaderName) &&
            s_shaderMap[i].skyBoxBase[0] != '\0') {
            entry = &s_shaderMap[i];
            break;
        }
    }
    if (entry == NULL) {
        static int s_skyMissReported = 0;
        if (!s_skyMissReported) {
            s_skyMissReported = 1;
            MetalTelemetryPrintf("metal_pbr_ibl", PRINT_ALL,
                "[Q3-PBR-IBL] sky-face lookup MISS shader='%s' (no entry or empty skyBoxBase)\n",
                shaderName);
        }
        return 0;
    }

    /* PBR Phase 6 v3 — auto-publish active map's sky stem to r_pbr_ibl_skybox.
     *
     * Every visible sky surface hits this fn each frame with its parent shader
     * name; the matched entry's skyBoxBase IS the map's authored sky stem
     * (parsed at .shader load time, line ~6336). Copying to the cvar lets the
     * Swift IBL builder source from the right env path on every map load
     * with zero engine plumbing — and Swift's per-frame cvar-string compare picks
     * the change up within one frame and invalidates the cached cubemap.
     *
     * Compare-then-set so we don't spam Cvar_Set every frame; only fires the
     * write when the active sky genuinely changes (i.e. once per map load
     * unless the user manually overrides the cvar). */
    if (entry->skyBoxBase[0] != '\0' &&
        ri.Cvar_Set != NULL && ri.Cvar_VariableString != NULL) {
        const char *cur = ri.Cvar_VariableString("r_pbr_ibl_skybox");
        if (cur == NULL || Q_stricmp(cur, entry->skyBoxBase) != 0) {
            MetalTelemetryPrintf("metal_pbr_ibl", PRINT_ALL,
                "[Q3-PBR-IBL] auto-detect: shader='%s' sky stem='%s' (was '%s')\n",
                shaderName, entry->skyBoxBase, cur ? cur : "<null>");
            ri.Cvar_Set("r_pbr_ibl_skybox", entry->skyBoxBase);
        }
    }

    ax = fabsf(nx); ay = fabsf(ny); az = fabsf(nz);
    if (az >= ax && az >= ay) {
        faceIdx = (nz >= 0.0f) ? 0 /*up*/ : 1 /*dn*/;
    } else if (ax >= ay) {
        faceIdx = (nx >= 0.0f) ? 2 /*ft*/ : 3 /*bk*/;
    } else {
        faceIdx = (ny >= 0.0f) ? 4 /*lf*/ : 5 /*rt*/;
    }

    if (entry->skyFaceTextures[faceIdx] != 0) {
        return entry->skyFaceTextures[faceIdx];
    }
    Com_sprintf(path, sizeof(path), "%s%s", entry->skyBoxBase, kSuffixes[faceIdx]);
    entry->skyFaceTextures[faceIdx] = RegisterTexture(path);
    return entry->skyFaceTextures[faceIdx];
}

static int ShaderMap_GetBlendMode(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    /* Read stage[0].blendMode as the shader's primary blend. The old
     * shader-level entry->blendMode field was a cached copy of the
     * same value; STEP 4 removed that cache so stages[] is the single
     * source of truth. */
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return 0;
    return entry->stages[0].blendMode;
}

static int ShaderMap_HasPolygonOffset(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    entry = ShaderMap_LookupEntry(name);
    return entry != NULL && entry->polygonOffset ? 1 : 0;
}

/* blendMode enum used throughout the stub and the Q3MetalWorldStage:
 *   0 = opaque     (no blend)
 *   1 = additive   (GL_SRC_ALPHA/GL_ONE — alpha-modulated additive)
 *   2 = alpha      (GL_SRC_ALPHA/GL_ONE_MINUS_SRC_ALPHA)
 *   3 = filter     (GL_DST_COLOR/GL_ZERO and commutative form GL_ZERO/GL_SRC_COLOR)
 *   4 = subtract   (GL_ZERO/GL_ONE_MINUS_SRC_COLOR — blood/bullet/shadow decals)
 *   5 = additive-full (GL_ONE/GL_ONE — full-intensity, ignores alpha)
 * CRITICAL: 1 and 5 MUST stay distinct. Merging them leaks full-intensity
 * explosion/glow shaders through an alpha-modulated pipeline (or vice versa),
 * producing scene-wide yellow/gold blowout when the alpha channel is close
 * to 1 across the full quad.
 */
static int BlendModeFromTokens(const char *src, const char *dst) {
    if (src == NULL || src[0] == '\0') return 0;

    /* Short Q3 aliases — these are dst-independent. "add" is the
     * Q3 shorthand for GL_ONE/GL_ONE (full-intensity additive). */
    if (!Q_stricmp(src, "add"))    return 5;
    if (!Q_stricmp(src, "blend"))  return 2;
    if (!Q_stricmp(src, "filter")) return 3;

    if (dst == NULL || dst[0] == '\0') return 0;

    /* Full-intensity additive (GL_ONE/GL_ONE) — explosion cores, muzzle
     * flash, rail core. Distinct from mode 1 (alpha-modulated). */
    if (!Q_stricmp(src, "GL_ONE") && !Q_stricmp(dst, "GL_ONE")) return 5;
    /* Alpha-modulated additive (GL_SRC_ALPHA/GL_ONE) — flame, glow,
     * particles. Source alpha attenuates the added colour. */
    if (!Q_stricmp(src, "GL_SRC_ALPHA") && !Q_stricmp(dst, "GL_ONE")) return 1;
    /* Alpha blend (transparent decals, glass). */
    if (!Q_stricmp(src, "GL_SRC_ALPHA") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_ALPHA")) return 2;
    /* Filter / modulate (lightmap pass, dark overlay). */
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_ZERO")) return 3;
    /* Q3 floor/portal shaders commonly use this for their final lightmap
     * modulation stage. The default framebuffer alpha is effectively 1, so
     * the RGB result is the same read-modify-write filter path, not an
     * opaque depth-writing pass. */
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_ONE_MINUS_DST_ALPHA")) return 3;
    /* Filter (commutative factor ordering — some shaders author this form). */
    if (!Q_stricmp(src, "GL_ZERO") && !Q_stricmp(dst, "GL_SRC_COLOR")) return 3;
    /* Subtractive darkening for decals (blood marks, bullet marks,
     * burn marks, markShadow). out = dst * (1 - src). */
    if (!Q_stricmp(src, "GL_ZERO") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_COLOR")) return 4;
    /* Opaque explicit (no-op blend). */
    if (!Q_stricmp(src, "GL_ONE") && !Q_stricmp(dst, "GL_ZERO")) return 0;
    /* Skip stage — GL_ZERO/GL_ZERO writes black. We render opaque-black
     * rather than dropping so the stage still consumes its slot; if a
     * shader relies on this being a no-op, promote to a dedicated drop
     * path later. */
    if (!Q_stricmp(src, "GL_ZERO") && !Q_stricmp(dst, "GL_ZERO")) return 0;

    /* Less-common combos caught by the STEP 3 warn path. These don't
     * map cleanly to our 4-mode pipeline (opaque/add/alpha/filter);
     * pick the closest semantic approximation. */

    /* src.a * src + src.a * dst = src.a * (src + dst). Alpha-scaled
     * sum — closest to alpha-blend in feel. */
    if (!Q_stricmp(src, "GL_SRC_ALPHA") && !Q_stricmp(dst, "GL_SRC_ALPHA")) return 2;
    /* (1-src.a) * (src + dst). Inverse-alpha fade — alpha-blend. */
    if (!Q_stricmp(src, "GL_ONE_MINUS_SRC_ALPHA") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_ALPHA")) return 2;
    /* (1-dst.a) * (src + dst). Used for "fade by destination alpha"
     * overlays; alpha-blend is the closest match. */
    if (!Q_stricmp(src, "GL_ONE_MINUS_DST_ALPHA") && !Q_stricmp(dst, "GL_ONE_MINUS_DST_ALPHA")) return 2;
    /* src * (src + dst). Color modulates itself onto the frame —
     * behaves like a filter/modulate pass (result is darker). */
    if (!Q_stricmp(src, "GL_SRC_COLOR") && !Q_stricmp(dst, "GL_SRC_COLOR")) return 3;
    /* (1-src) * (src + dst). Inverse-color filter, still modulative. */
    if (!Q_stricmp(src, "GL_ONE_MINUS_SRC_COLOR") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_COLOR")) return 3;

    /* GL_DST_COLOR / X family — all read the framebuffer as a multiplier
     * (read-modify-write). Q3 uses these for floor / portal / lightmap
     * stages. ALL must route to filter so depth-write stays off; otherwise
     * the stage corrupts the depth buffer and surfaces behind it leak
     * through (q3dm6 floor → lit-walls / lava bleed-through, demo four
     * 0:33–0:35). Mirrors ioq3 `depthMaskBits = 0` rule for any blend. */
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_ALPHA")) return 3;
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_COLOR")) return 3;
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_ONE"))                  return 3;
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_SRC_ALPHA"))            return 3;
    if (!Q_stricmp(src, "GL_DST_COLOR") && !Q_stricmp(dst, "GL_SRC_COLOR"))            return 3;
    /* (1-dst.color)*src — invert-multiply. Filter-class (depth-read-only). */
    if (!Q_stricmp(src, "GL_ONE_MINUS_DST_COLOR") && !Q_stricmp(dst, "GL_ZERO"))               return 3;
    if (!Q_stricmp(src, "GL_ONE_MINUS_DST_COLOR") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_ALPHA")) return 2;
    /* GL_ZERO / X family — source contributes nothing; result is purely a
     * destination scale. Pass-through / dst-alpha-multiply / etc. All
     * filter-class. */
    if (!Q_stricmp(src, "GL_ZERO") && !Q_stricmp(dst, "GL_ONE"))       return 3;
    if (!Q_stricmp(src, "GL_ZERO") && !Q_stricmp(dst, "GL_SRC_ALPHA")) return 3;
    /* GL_ONE / X additive variants. Premultiplied alpha + alpha-modulated
     * additive — closest to alpha (mode 2, depth-read-only).  */
    if (!Q_stricmp(src, "GL_ONE") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_ALPHA")) return 2;
    if (!Q_stricmp(src, "GL_ONE") && !Q_stricmp(dst, "GL_ONE_MINUS_SRC_COLOR")) return 2;
    if (!Q_stricmp(src, "GL_ONE") && !Q_stricmp(dst, "GL_SRC_ALPHA"))            return 2;
    if (!Q_stricmp(src, "GL_ONE") && !Q_stricmp(dst, "GL_SRC_COLOR"))            return 3;
    /* (1-src.a)*src + dst*src.a — inverted alpha (decal trick). Alpha-class. */
    if (!Q_stricmp(src, "GL_ONE_MINUS_SRC_ALPHA") && !Q_stricmp(dst, "GL_SRC_ALPHA")) return 2;

    /* Unknown combo: warn once and fall back to filter (depth-read-only).
     * Routing the unclassified default to filter instead of opaque
     * mirrors ioq3 tr_shader.c's `depthMaskBits = 0 if blendFunc set`
     * invariant — losing precise blend math is far less visible than the
     * depth-corruption that comes from running with depth-write ON. */
    {
        static char s_unknownSeen[64][64];
        static int s_unknownCount = 0;
        char combo[64];
        int u;
        qboolean seen = qfalse;
        Com_sprintf(combo, sizeof(combo), "%s|%s", src, dst);
        for (u = 0; u < s_unknownCount; ++u) {
            if (!Q_stricmp(s_unknownSeen[u], combo)) { seen = qtrue; break; }
        }
        if (!seen && s_unknownCount < (int)(sizeof(s_unknownSeen) / sizeof(s_unknownSeen[0]))) {
            Q_strncpyz(s_unknownSeen[s_unknownCount++], combo, sizeof(s_unknownSeen[0]));
            ri.Printf(PRINT_WARNING, "Metal shader: unrecognized blendFunc '%s %s' → filter (depth-write off)\n", src, dst);
        }
    }
    return 3;
}

static uint32_t GLBlendFactorFromToken(const char *token) {
    if (token == NULL || token[0] == '\0') return Q3_GL_ONE;
    if (!Q_stricmp(token, "GL_ZERO")) return Q3_GL_ZERO;
    if (!Q_stricmp(token, "GL_ONE")) return Q3_GL_ONE;
    if (!Q_stricmp(token, "GL_SRC_COLOR")) return Q3_GL_SRC_COLOR;
    if (!Q_stricmp(token, "GL_ONE_MINUS_SRC_COLOR")) return Q3_GL_ONE_MINUS_SRC_COLOR;
    if (!Q_stricmp(token, "GL_SRC_ALPHA")) return Q3_GL_SRC_ALPHA;
    if (!Q_stricmp(token, "GL_ONE_MINUS_SRC_ALPHA")) return Q3_GL_ONE_MINUS_SRC_ALPHA;
    if (!Q_stricmp(token, "GL_DST_ALPHA")) return Q3_GL_DST_ALPHA;
    if (!Q_stricmp(token, "GL_ONE_MINUS_DST_ALPHA")) return Q3_GL_ONE_MINUS_DST_ALPHA;
    if (!Q_stricmp(token, "GL_DST_COLOR")) return Q3_GL_DST_COLOR;
    if (!Q_stricmp(token, "GL_ONE_MINUS_DST_COLOR")) return Q3_GL_ONE_MINUS_DST_COLOR;
    if (!Q_stricmp(token, "add")) return Q3_GL_ONE;
    if (!Q_stricmp(token, "blend")) return Q3_GL_SRC_ALPHA;
    if (!Q_stricmp(token, "filter")) return Q3_GL_DST_COLOR;
    return Q3_GL_ONE;
}

static uint32_t GLBlendDstFromTokens(const char *src, const char *dst) {
    if (src != NULL && !Q_stricmp(src, "add")) return Q3_GL_ONE;
    if (src != NULL && !Q_stricmp(src, "blend")) return Q3_GL_ONE_MINUS_SRC_ALPHA;
    if (src != NULL && !Q_stricmp(src, "filter")) return Q3_GL_ZERO;
    return GLBlendFactorFromToken(dst);
}

static Q3cTcGen CleanTcGenFromMetal(int tcGen, int useLightmap) {
    if (useLightmap) return Q3C_TCGEN_LIGHTMAP;
    if (tcGen == 1) return Q3C_TCGEN_ENVIRONMENT_MAPPED;
    if (tcGen == 2) return Q3C_TCGEN_VECTOR;
    return Q3C_TCGEN_BASE;
}

static void ApplyCleanStageToMetalStage(const Q3cShaderStage *clean,
                                        Q3MetalStage *stage) {
    int i;
    if (clean == NULL || stage == NULL) return;
    if (clean->image[0]) Q_strncpyz(stage->mapPath, clean->image, sizeof(stage->mapPath));
    stage->useLightmap = clean->isLightmap ? 1 : 0;
    if (clean->animFrameCount > 0) {
        int count = (int)clean->animFrameCount;
        if (count > METAL_ANIMMAP_MAX_FRAMES) count = METAL_ANIMMAP_MAX_FRAMES;
        stage->animFrameCount = count;
        stage->animFps = clean->animFrequency;
        for (i = 0; i < count; ++i) {
            Q_strncpyz(stage->animFrames[i], clean->animFrames[i], MAX_QPATH);
        }
        Q_strncpyz(stage->mapPath, stage->animFrames[0], sizeof(stage->mapPath));
    }
    stage->tcGen = (clean->tcGen == Q3C_TCGEN_ENVIRONMENT_MAPPED) ? 1 :
                   (clean->tcGen == Q3C_TCGEN_VECTOR) ? 2 : 0;
    stage->tcGenVec0[0] = clean->tcGenVectors[0][0];
    stage->tcGenVec0[1] = clean->tcGenVectors[0][1];
    stage->tcGenVec0[2] = clean->tcGenVectors[0][2];
    stage->tcGenVec0[3] = 0.0f;
    stage->tcGenVec1[0] = clean->tcGenVectors[1][0];
    stage->tcGenVec1[1] = clean->tcGenVectors[1][1];
    stage->tcGenVec1[2] = clean->tcGenVectors[1][2];
    stage->tcGenVec1[3] = 0.0f;
    stage->rawSrcBlend = clean->srcBlend ? clean->srcBlend : Q3_GL_ONE;
    stage->rawDstBlend = clean->dstBlend;
    stage->depthFunc = clean->depthFunc;
    stage->depthWrite = clean->depthWrite ? 1 : stage->depthWrite;
    stage->alphaFunc = (int)clean->alphaFunc;
    stage->wrapClampMode = (int)clean->wrapClampMode;
}

static int ShaderMap_GetAlphaFunc(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return 0;
    return entry->stages[0].alphaFunc;
}

static int ShaderMap_GetTcGenEnv(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    entry = ShaderMap_LookupEntry(name);
    return (entry && entry->tcGenEnv) ? 1 : 0;
}

/* Stage 0 rgbGen for a shader name. Entity pipeline uses this so
 * chrome shells (rgbGen identity) bypass the per-vertex Lambert
 * color that would otherwise dim their full-bright reflection. */
static int ShaderMap_GetRgbGen(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return 0;
    return entry->stages[0].rgbGen;
}

static int ShaderMap_GetRgbGenExplicit(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return 0;
    return entry->stages[0].rgbGenExplicit ? 1 : 0;
}

/* Stage 0 alphaGen. Entity fragment honors identity by forcing alpha
 * to 1.0 regardless of per-vertex alpha, matching upstream
 * AGEN_IDENTITY semantics. */
static int ShaderMap_GetAlphaGen(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 0;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return 0;
    return entry->stages[0].alphaGen;
}

/* Copy stage 0's rgbGen wave parameters (base, amp, phase, freq) so
 * the entity fragment can evaluate the glow wave per frame when its
 * stage uses rgbGen wave. Zeroed when the shader doesn't specify a
 * wave. */
static void ShaderMap_GetRgbWave(const char *name, int *func, float *base, float *amp,
                                 float *phase, float *freq) {
    const metalShaderMap_t *entry;
    if (func) *func = 1; /* default to sin */
    if (base) *base = 0.0f;
    if (amp) *amp = 0.0f;
    if (phase) *phase = 0.0f;
    if (freq) *freq = 0.0f;
    if (name == NULL || name[0] == '\0') return;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return;
    if (func)  *func  = entry->stages[0].rgbWaveFunc;
    if (base)  *base  = entry->stages[0].rgbWaveBase;
    if (amp)   *amp   = entry->stages[0].rgbWaveAmp;
    if (phase) *phase = entry->stages[0].rgbWavePhase;
    if (freq)  *freq  = entry->stages[0].rgbWaveFreq;
}

/* Fetch the shader-level deformVertexes wave parameters from stage 0
 * of the resolved shader-map entry. The legacy parser at the registration
 * site stamps these onto every stage (line ~6865) after Q3cShaderGraph_
 * AddDeform captures them at depth==1, so stage 0 is always representative.
 * RegisterTexture calls this so the texture (which is what cgame's
 * customShader resolves to) carries the deform info to the entity uniforms
 * — without this hop, ApplyCleanStageToMetalStage's narrower copy drops
 * the deform fields and the quad shell collapses into the gun silhouette. */
static void ShaderMap_GetDeformWave(const char *name, int *func, float *div, float *base,
                                    float *amp, float *phase, float *freq) {
    const metalShaderMap_t *entry;
    if (func)  *func  = 0;
    if (div)   *div   = 1.0f;
    if (base)  *base  = 0.0f;
    if (amp)   *amp   = 0.0f;
    if (phase) *phase = 0.0f;
    if (freq)  *freq  = 0.0f;
    if (name == NULL || name[0] == '\0') return;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return;
    if (func)  *func  = (int)entry->stages[0].deformWaveFunc;
    if (div)   *div   = entry->stages[0].deformWaveDiv;
    if (base)  *base  = entry->stages[0].deformWaveBase;
    if (amp)   *amp   = entry->stages[0].deformWaveAmp;
    if (phase) *phase = entry->stages[0].deformWavePhase;
    if (freq)  *freq  = entry->stages[0].deformWaveFreq;
}

static void ShaderMap_GetAlphaWave(const char *name, int *func, float *base, float *amp,
                                   float *phase, float *freq) {
    const metalShaderMap_t *entry;
    if (func) *func = 1;
    if (base) *base = 0.0f;
    if (amp) *amp = 0.0f;
    if (phase) *phase = 0.0f;
    if (freq) *freq = 0.0f;
    if (name == NULL || name[0] == '\0') return;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return;
    if (func)  *func  = entry->stages[0].alphaWaveFunc;
    if (base)  *base  = entry->stages[0].alphaWaveBase;
    if (amp)   *amp   = entry->stages[0].alphaWaveAmp;
    if (phase) *phase = entry->stages[0].alphaWavePhase;
    if (freq)  *freq  = entry->stages[0].alphaWaveFreq;
}

/* Copy stage 0's rgbGen const tint. Zeroed when shader doesn't use
 * `rgbGen const` — the entity fragment multiplies texel by this
 * value only when rgbGenMode == 4. */
static void ShaderMap_GetRgbConst(const char *name, float outRgb[3]) {
    const metalShaderMap_t *entry;
    outRgb[0] = outRgb[1] = outRgb[2] = 1.0f;
    if (name == NULL || name[0] == '\0') return;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return;
    outRgb[0] = entry->stages[0].rgbConstColor[0];
    outRgb[1] = entry->stages[0].rgbConstColor[1];
    outRgb[2] = entry->stages[0].rgbConstColor[2];
}

static float ShaderMap_GetAlphaConst(const char *name) {
    const metalShaderMap_t *entry;
    if (name == NULL || name[0] == '\0') return 1.0f;
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return 1.0f;
    return entry->stages[0].alphaConst;
}

/* Stage 0's tcMod chain for a shader name. Entity pipeline consumes
 * this through metalTexture_t so the fragment can run scroll/rotate
 * after tcGen env. Returns count=0 when the shader has no tcMods or
 * the name fails to resolve. */
static void ShaderMap_GetTcMods(const char *name, int *outCount, Q3TcMod *outMods) {
    const metalShaderMap_t *entry;
    int i;
    if (outCount) *outCount = 0;
    if (name == NULL || name[0] == '\0' || outMods == NULL || outCount == NULL) return;
    for (i = 0; i < Q3_MAX_TCMODS; ++i) {
        outMods[i].type = 0;
        outMods[i].params[0] = 0.0f;
        outMods[i].params[1] = 0.0f;
        outMods[i].params[2] = 0.0f;
        outMods[i].params[3] = 0.0f;
    }
    entry = ShaderMap_LookupEntry(name);
    if (entry == NULL || entry->stageCount <= 0) return;
    *outCount = entry->stages[0].tcModCount;
    if (*outCount > Q3_MAX_TCMODS) *outCount = Q3_MAX_TCMODS;
    for (i = 0; i < *outCount; ++i) {
        outMods[i] = entry->stages[0].tcMods[i];
    }
}

/* Current frame's texture handle for a known animated slot. Caller
 * already validated the slot; returns 0 on bad input to play safe. */
static qhandle_t ShaderMap_AnimatedSlotCurrentHandle(int encodedSlot, float shaderTime) {
    int slot = encodedSlot / Q3_MAX_STAGES;
    int stageIndex = encodedSlot % Q3_MAX_STAGES;
    metalShaderMap_t *entry;
    Q3MetalStage *stage = NULL;
    float fps;
    int frameIdx;
    if (slot < 0 || slot >= s_shaderMapCount) return 0;
    shaderTime = Q3MetalRenderer_DiagnosticShaderTime(shaderTime);
    entry = &s_shaderMap[slot];
    if (stageIndex >= 0 && stageIndex < entry->stageCount) {
        stage = &entry->stages[stageIndex];
    }
    if (stage != NULL && stage->animFrameCount > 0) {
        fps = (stage->animFps > 0.0f) ? stage->animFps : 8.0f;
        frameIdx = (int)(shaderTime * fps) % stage->animFrameCount;
        if (frameIdx < 0) frameIdx = 0;
        if (stage->animTextures[frameIdx] == 0) {
            stage->animTextures[frameIdx] = RegisterTexture(stage->animFrames[frameIdx]);
        }
        return stage->animTextures[frameIdx];
    }
    if (entry->animFrameCount <= 0) return 0;
    fps = (entry->animFps > 0.0f) ? entry->animFps : 8.0f;
    frameIdx = (int)(shaderTime * fps) % entry->animFrameCount;
    if (frameIdx < 0) frameIdx = 0;
    if (s_shaderMap[slot].animTextures[frameIdx] == 0) {
        s_shaderMap[slot].animTextures[frameIdx] =
            RegisterTexture(s_shaderMap[slot].animFrames[frameIdx]);
    }
    return s_shaderMap[slot].animTextures[frameIdx];
}

static void ShaderMap_Register(const char *name, const char *path, qboolean tcGenEnv) {
    if (s_shaderMapCount >= MAX_SHADER_MAP_ENTRIES) return;
    if (ShaderMap_Lookup(name) != NULL) return; /* first wins */
    Q_strncpyz(s_shaderMap[s_shaderMapCount].shaderName, name,
        sizeof(s_shaderMap[0].shaderName));
    Q_strncpyz(s_shaderMap[s_shaderMapCount].mapPath, path,
        sizeof(s_shaderMap[0].mapPath));
    s_shaderMap[s_shaderMapCount].tcGenEnv = tcGenEnv;
    s_shaderMap[s_shaderMapCount].animFrameCount = 0;
    s_shaderMap[s_shaderMapCount].animFps = 0.0f;
    s_shaderMap[s_shaderMapCount].cullMode = METAL_SHADER_CULL_BACK;
    s_shaderMap[s_shaderMapCount].stageCount = 0;
    s_shaderMap[s_shaderMapCount].pbrMatClass = q3_pbr_classify_shader(name);
    q3_pbr_class_params(s_shaderMap[s_shaderMapCount].pbrMatClass,
                        &s_shaderMap[s_shaderMapCount].pbrRoughness,
                        &s_shaderMap[s_shaderMapCount].pbrMetallic);
    s_shaderMapCount += 1;
}

/* Register an animated shader entry. frames[] contains up to frameCount
 * texture paths. Later animation resolves to the current frame based on
 * cls.realtime. */
static void ShaderMap_RegisterAnimated(const char *name,
                                       char frames[][MAX_QPATH],
                                       int frameCount,
                                       float fps,
                                       qboolean tcGenEnv) {
    int i;
    int maxFrames = frameCount < METAL_ANIMMAP_MAX_FRAMES ? frameCount : METAL_ANIMMAP_MAX_FRAMES;
    if (s_shaderMapCount >= MAX_SHADER_MAP_ENTRIES) return;
    if (ShaderMap_Lookup(name) != NULL) return;
    if (maxFrames <= 0) return;
    Q_strncpyz(s_shaderMap[s_shaderMapCount].shaderName, name,
        sizeof(s_shaderMap[0].shaderName));
    Q_strncpyz(s_shaderMap[s_shaderMapCount].mapPath, frames[0],
        sizeof(s_shaderMap[0].mapPath));
    s_shaderMap[s_shaderMapCount].tcGenEnv = tcGenEnv;
    s_shaderMap[s_shaderMapCount].animFrameCount = maxFrames;
    s_shaderMap[s_shaderMapCount].animFps = (fps > 0.0f) ? fps : 8.0f;
    s_shaderMap[s_shaderMapCount].cullMode = METAL_SHADER_CULL_BACK;
    s_shaderMap[s_shaderMapCount].stageCount = 0;
    s_shaderMap[s_shaderMapCount].pbrMatClass = q3_pbr_classify_shader(name);
    q3_pbr_class_params(s_shaderMap[s_shaderMapCount].pbrMatClass,
                        &s_shaderMap[s_shaderMapCount].pbrRoughness,
                        &s_shaderMap[s_shaderMapCount].pbrMetallic);
    for (i = 0; i < maxFrames; ++i) {
        Q_strncpyz(s_shaderMap[s_shaderMapCount].animFrames[i], frames[i],
                   sizeof(s_shaderMap[0].animFrames[i]));
        s_shaderMap[s_shaderMapCount].animTextures[i] = 0;
    }
    s_shaderMapCount += 1;
}

static qboolean NormalizeFogColorChannels(const char *shaderName, float fogColor[3]) {
    float raw[3];
    float maxChannel;
    float scale = 0.0f;
    raw[0] = fogColor[0];
    raw[1] = fogColor[1];
    raw[2] = fogColor[2];
    maxChannel = raw[0];
    if (raw[1] > maxChannel) maxChannel = raw[1];
    if (raw[2] > maxChannel) maxChannel = raw[2];
    if (maxChannel <= 1.5f) {
        return qfalse;
    }
    /* Q3 fogparms are authored in 0..1, but some community shaders
     * shipped percentage-style colors (`64 0 0` == .64 red). Treat
     * 0..100 as percent, and only fall back to byte normalization for
     * larger 0..255 values. */
    if (maxChannel <= 100.0f) {
        scale = 100.0f;
    } else if (maxChannel <= 255.0f) {
        scale = 255.0f;
    }
    if (scale > 0.0f) {
        fogColor[0] = raw[0] / scale;
        fogColor[1] = raw[1] / scale;
        fogColor[2] = raw[2] / scale;
        MetalTelemetryPrintf("metal_fog", PRINT_ALL,
            "[Q3-FOG] normalized fogparms shader='%s' source=(%.3f,%.3f,%.3f) raw=(%.3f,%.3f,%.3f) scale=%.0f\n",
            shaderName, raw[0], raw[1], raw[2],
            fogColor[0], fogColor[1], fogColor[2], scale);
        return qtrue;
    }
    return qfalse;
}

static void ParseShaderText(const char *text) {
    const char *p = text;
    const char *token;

    while (1) {
        char shaderName[128];
        char animFrames[METAL_ANIMMAP_MAX_FRAMES][MAX_QPATH];
        int animFrameCount;
        float animFps;
        int depth;
        qboolean inStage;
        qboolean gotAnim;
        qboolean tcGenEnv;
        int cullMode;
        /* Top-level deformVertexes wave: parsed at depth==1, stamped
         * onto every stage on shader close (same pattern as cullMode).
         * func=0 means the shader has no deform. */
        int deformWaveFunc;
        float deformWaveDiv;
        float deformWaveBase;
        float deformWaveAmp;
        float deformWavePhase;
        float deformWaveFreq;
        int deformMoveFunc;
        float deformMoveVector[3];
        float deformMoveBase;
        float deformMoveAmp;
        float deformMovePhase;
        float deformMoveFreq;
        /* Top-level deformVertexes bulge — parsed at depth==1, stamped
         * onto every stage on shader close. bulgeWidth=0 means no
         * bulge (MSL skips the block). Used by q3dm4's gothic_block /
         * wallhead organic tube decorations. */
        float deformBulgeWidth;
        float deformBulgeHeight;
        float deformBulgeSpeed;
        /* deformVertexes autosprite/autoSprite2 (1/2). 0 = no autosprite. */
        int topAutospriteMode;
        char skyBoxBase[MAX_QPATH];
        qboolean gotSkyParms;
        qboolean gotPortal;
        qboolean gotPolygonOffset;
        qboolean gotFog;
        qboolean gotLightmapStage;
        qboolean gotFlare;
        qboolean gotSky;
        qboolean gotNoDraw;   /* surfaceparm nodraw — skip surface entirely */
        float fogColor[3];
        float fogDistance;
        Q3MetalStage cur;
        Q3MetalStage stages[Q3_MAX_STAGES];
        Q3cShaderGraph cleanGraph;
        Q3cShaderStage *cleanStage;
        int stagesCount;

        token = COM_ParseExt(&p, qtrue);
        if (!token[0]) break;
        Q_strncpyz(shaderName, token, sizeof(shaderName));

        token = COM_ParseExt(&p, qtrue);
        if (token[0] != '{') continue;

        animFrameCount = 0;
        animFps = 0.0f;
        depth = 1;
        inStage = qfalse;
        gotAnim = qfalse;
        tcGenEnv = qfalse;
        cullMode = METAL_SHADER_CULL_BACK;
        deformWaveFunc = 0;
        deformWaveDiv = 1.0f;
        deformWaveBase = 0.0f;
        deformWaveAmp = 0.0f;
        deformWavePhase = 0.0f;
        deformWaveFreq = 0.0f;
        deformMoveFunc = 0;
        deformMoveVector[0] = deformMoveVector[1] = deformMoveVector[2] = 0.0f;
        deformMoveBase = 0.0f;
        deformMoveAmp = 0.0f;
        deformMovePhase = 0.0f;
        deformMoveFreq = 0.0f;
        deformBulgeWidth = 0.0f;
        deformBulgeHeight = 0.0f;
        deformBulgeSpeed = 0.0f;
        topAutospriteMode = 0;
        skyBoxBase[0] = '\0';
        gotSkyParms = qfalse;
        gotPortal = qfalse;
        gotPolygonOffset = qfalse;
        gotFog = qfalse;
        gotLightmapStage = qfalse;
        gotFlare = qfalse;
        gotSky = qfalse;
        gotNoDraw = qfalse;
        fogColor[0] = fogColor[1] = fogColor[2] = 0.0f;
        fogDistance = 0.0f;
        Com_Memset(&cur, 0, sizeof(cur));
        cur.rawSrcBlend = Q3_GL_ONE;
        cur.rawDstBlend = Q3_GL_ZERO;
        cur.alphaConst = 1.0f;
        Com_Memset(stages, 0, sizeof(stages));
        Q3cShaderGraph_Clear(&cleanGraph);
        Q_strncpyz(cleanGraph.name, shaderName, sizeof(cleanGraph.name));
        cleanGraph.cullType = (uint32_t)cullMode;
        cleanStage = NULL;
        stagesCount = 0;

        while (depth > 0) {
            token = COM_ParseExt(&p, qtrue);
            if (!token[0]) break;

            if (token[0] == '{' && token[1] == '\0') {
                depth += 1;
                if (depth == 2) {
                    inStage = qtrue;
                    Com_Memset(&cur, 0, sizeof(cur));
                    cur.rawSrcBlend = Q3_GL_ONE;
                    cur.rawDstBlend = Q3_GL_ZERO;
                    /* alphaConst defaults to 1.0 so a stage that sets
                     * alphaGen const without a numeric argument stays
                     * opaque instead of going fully transparent. */
                    cur.alphaConst = 1.0f;
                    cleanStage = Q3cShaderGraph_AddStage(&cleanGraph);
                }
                continue;
            }
            if (token[0] == '}' && token[1] == '\0') {
                depth -= 1;
                /* Only append on stage-close (depth 2→1). The outer
                 * shader-close (depth 1→0) previously also hit this and
                 * appended a stale cur as a duplicate/bogus stage. */
                if (depth == 1) {
                    inStage = qfalse;
                    if (stagesCount < Q3_MAX_STAGES &&
                        (cur.mapPath[0] != '\0' || cur.animFrameCount > 0 || cur.useLightmap)) {
                        ApplyCleanStageToMetalStage(cleanStage, &cur);
                        stages[stagesCount++] = cur;
                    }
                    cleanStage = NULL;
                }
                continue;
            }

            if (!inStage) {
                if (!gotSkyParms && !Q_stricmp(token, "skyparms")) {
                    token = COM_ParseExt(&p, qfalse);
                    if (token[0] && Q_stricmp(token, "-") != 0) {
                        Q_strncpyz(skyBoxBase, token, sizeof(skyBoxBase));
                        gotSkyParms = qtrue;
                    }
                    gotSky = qtrue;   /* skyparms always implies sky */
                } else if (!Q_stricmp(token, "surfaceparm")) {
                    /* surfaceparm <keyword>. We care about:
                     *   `sky`    — BSP/compiler flag only; see skyparms above
                     *   `nodraw` — utility brush (caulk, hint, clip,
                     *              weapclip, origin, areaportal,
                     *              clusterportal, donotenter, trigger,
                     *              skip). Vanilla Q3 silently SKIPS these
                     *              surfaces at render time; without the
                     *              skip they appear as translucent grey
                     *              cones / opaque utility planes (light
                     *              projection cones in q3dm10/dm17,
                     *              huge black sky-cover plane, gray
                     *              carrier rectangles behind torch flames).
                     *              15 shaders in pak0/scripts/common.shader
                     *              and 1 in base_light.shader carry it.
                     * NOTE: `surfaceparm fog` is NOT used here to mark a
                     * fog volume — q3dm6 and other pak0 shaders use it
                     * on regular floor brushes where `surfaceparm` is a
                     * content tag rather than a "this brush is a fog
                     * volume" signal. The reliable fog-volume marker is
                     * `fogparms`, which only true fog volumes declare. */
                    token = COM_ParseExt(&p, qfalse);
                    /* surfaceparm sky is a BSP/compiler flag. Only skyparms
                     * enables the sky renderer (as in Quake ParseSkyParms).
                     * xblacksky_dm7 has the flag but deliberately draws a
                     * regular opaque black stage, including depth and fog. */
                    if (token[0] && !Q_stricmp(token, "nodraw")) {
                        gotNoDraw = qtrue;
                    }
                } else if (!gotPortal && !Q_stricmp(token, "portal")) {
                    gotPortal = qtrue;
                } else if (!Q_stricmp(token, "polygonOffset")) {
                    gotPolygonOffset = qtrue;
                } else if (!Q_stricmp(token, "cull")) {
                    token = COM_ParseExt(&p, qfalse);
                    if (token[0] &&
                        (!Q_stricmp(token, "disable") ||
                         !Q_stricmp(token, "twosided") ||
                         !Q_stricmp(token, "none"))) {
                        cullMode = METAL_SHADER_CULL_DISABLE;
                    } else if (token[0] && !Q_stricmp(token, "front")) {
                        cullMode = METAL_SHADER_CULL_FRONT;
                    } else {
                        cullMode = METAL_SHADER_CULL_BACK;
                    }
                    cleanGraph.cullType = (uint32_t)cullMode;
                } else if (!Q_stricmp(token, "deformVertexes") ||
                           !Q_stricmp(token, "deformvertexes")) {
                    /* Top-level shader directive — applies to all
                     * stages. We implement `wave`; other variants are
                     * parsed-and-discarded so the token stream stays in
                     * sync. Wave syntax:
                     *   deformVertexes wave <div> <func> <base> <amp> <phase> <freq>
                     * func is sin/triangle/square/sawtooth/inversesawtooth.
                     * COM_ParseExt aliases its static buffer; copy each
                     * token to a local before parsing the next. */
                    char modeBuf[MAX_TOKEN_CHARS];
                    Q_strncpyz(modeBuf, COM_ParseExt(&p, qfalse), sizeof(modeBuf));
                    if (!Q_stricmp(modeBuf, "wave")) {
                        char divBuf[MAX_TOKEN_CHARS], funcBuf[MAX_TOKEN_CHARS];
                        char baseBuf[MAX_TOKEN_CHARS], ampBuf[MAX_TOKEN_CHARS];
                        char phaseBuf[MAX_TOKEN_CHARS], freqBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(divBuf,   COM_ParseExt(&p, qfalse), sizeof(divBuf));
                        Q_strncpyz(funcBuf,  COM_ParseExt(&p, qfalse), sizeof(funcBuf));
                        Q_strncpyz(baseBuf,  COM_ParseExt(&p, qfalse), sizeof(baseBuf));
                        Q_strncpyz(ampBuf,   COM_ParseExt(&p, qfalse), sizeof(ampBuf));
                        Q_strncpyz(phaseBuf, COM_ParseExt(&p, qfalse), sizeof(phaseBuf));
                        Q_strncpyz(freqBuf,  COM_ParseExt(&p, qfalse), sizeof(freqBuf));
                        int fn = 1; /* default sin */
                        if (!Q_stricmp(funcBuf, "sin")) fn = 1;
                        else if (!Q_stricmp(funcBuf, "triangle")) fn = 2;
                        else if (!Q_stricmp(funcBuf, "square")) fn = 3;
                        else if (!Q_stricmp(funcBuf, "sawtooth")) fn = 4;
                        else if (!Q_stricmp(funcBuf, "inversesawtooth") ||
                                 !Q_stricmp(funcBuf, "inverseSawtooth")) fn = 5;
                        deformWaveFunc  = fn;
                        deformWaveDiv   = (float)atof(divBuf);
                        if (deformWaveDiv == 0.0f) deformWaveDiv = 1.0f;
                        deformWaveBase  = (float)atof(baseBuf);
                        deformWaveAmp   = (float)atof(ampBuf);
                        deformWavePhase = (float)atof(phaseBuf);
                        deformWaveFreq  = (float)atof(freqBuf);
                        {
                            float args[8] = {
                                deformWaveDiv, (float)fn, deformWaveBase, deformWaveAmp,
                                deformWavePhase, deformWaveFreq, 0.0f, 0.0f
                            };
                            Q3cShaderGraph_AddDeform(&cleanGraph, Q3C_DEFORM_WAVE, args, 8);
                        }
                    } else if (!Q_stricmp(modeBuf, "bulge")) {
                        /* `bulge <bulgewidth> <bulgeheight> <bulgespeed>` —
                         * captured into shader-level locals and stamped
                         * onto every stage on shader close (mirrors the
                         * deformWave pattern at line ~6960). q3dm4's
                         * gothic_block/wallhead organic tube decorations
                         * need this; without it the MSL world vertex
                         * shader's bulge block stays branchless. */
                        char widthBuf[MAX_TOKEN_CHARS];
                        char heightBuf[MAX_TOKEN_CHARS];
                        char speedBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(widthBuf,  COM_ParseExt(&p, qfalse), sizeof(widthBuf));
                        Q_strncpyz(heightBuf, COM_ParseExt(&p, qfalse), sizeof(heightBuf));
                        Q_strncpyz(speedBuf,  COM_ParseExt(&p, qfalse), sizeof(speedBuf));
                        deformBulgeWidth  = (float)atof(widthBuf);
                        deformBulgeHeight = (float)atof(heightBuf);
                        deformBulgeSpeed  = (float)atof(speedBuf);
                    } else if (!Q_stricmp(modeBuf, "move")) {
                        char xBuf[MAX_TOKEN_CHARS], yBuf[MAX_TOKEN_CHARS], zBuf[MAX_TOKEN_CHARS];
                        char funcBuf[MAX_TOKEN_CHARS], baseBuf[MAX_TOKEN_CHARS];
                        char ampBuf[MAX_TOKEN_CHARS], phaseBuf[MAX_TOKEN_CHARS], freqBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(xBuf,     COM_ParseExt(&p, qfalse), sizeof(xBuf));
                        Q_strncpyz(yBuf,     COM_ParseExt(&p, qfalse), sizeof(yBuf));
                        Q_strncpyz(zBuf,     COM_ParseExt(&p, qfalse), sizeof(zBuf));
                        Q_strncpyz(funcBuf,  COM_ParseExt(&p, qfalse), sizeof(funcBuf));
                        Q_strncpyz(baseBuf,  COM_ParseExt(&p, qfalse), sizeof(baseBuf));
                        Q_strncpyz(ampBuf,   COM_ParseExt(&p, qfalse), sizeof(ampBuf));
                        Q_strncpyz(phaseBuf, COM_ParseExt(&p, qfalse), sizeof(phaseBuf));
                        Q_strncpyz(freqBuf,  COM_ParseExt(&p, qfalse), sizeof(freqBuf));
                        if (xBuf[0] && yBuf[0] && zBuf[0] && funcBuf[0]) {
                            int fn = 1;
                            if (!Q_stricmp(funcBuf, "sin")) fn = 1;
                            else if (!Q_stricmp(funcBuf, "triangle")) fn = 2;
                            else if (!Q_stricmp(funcBuf, "square")) fn = 3;
                            else if (!Q_stricmp(funcBuf, "sawtooth")) fn = 4;
                            else if (!Q_stricmp(funcBuf, "inversesawtooth") ||
                                     !Q_stricmp(funcBuf, "inverseSawtooth")) fn = 5;
                            deformMoveFunc = fn;
                            deformMoveVector[0] = (float)atof(xBuf);
                            deformMoveVector[1] = (float)atof(yBuf);
                            deformMoveVector[2] = (float)atof(zBuf);
                            deformMoveBase = baseBuf[0] ? (float)atof(baseBuf) : 0.0f;
                            deformMoveAmp = ampBuf[0] ? (float)atof(ampBuf) : 0.0f;
                            deformMovePhase = phaseBuf[0] ? (float)atof(phaseBuf) : 0.0f;
                            deformMoveFreq = freqBuf[0] ? (float)atof(freqBuf) : 0.0f;
                            {
                                float args[8] = {
                                    deformMoveVector[0], deformMoveVector[1], deformMoveVector[2],
                                    (float)fn, deformMoveBase, deformMoveAmp,
                                    deformMovePhase, deformMoveFreq
                                };
                                Q3cShaderGraph_AddDeform(&cleanGraph, Q3C_DEFORM_MOVE, args, 8);
                            }
                        }
                    } else if (!Q_stricmp(modeBuf, "normal")) {
                        /* `normal <amplitude> <frequency>` — 2 args. Skip. */
                        (void)COM_ParseExt(&p, qfalse);
                        (void)COM_ParseExt(&p, qfalse);
                    } else if (!Q_stricmp(modeBuf, "autosprite")) {
                        /* 0 args. Tag the shader; transform deferred. */
                        topAutospriteMode = 1;
                        Q3cShaderGraph_AddDeform(&cleanGraph, Q3C_DEFORM_AUTOSPRITE, NULL, 0);
                    } else if (!Q_stricmp(modeBuf, "autoSprite2") ||
                               !Q_stricmp(modeBuf, "autosprite2")) {
                        /* 0 args. Tag the shader; transform deferred. */
                        topAutospriteMode = 2;
                        Q3cShaderGraph_AddDeform(&cleanGraph, Q3C_DEFORM_AUTOSPRITE2, NULL, 0);
                    }
                    /* `projectionShadow` / `text0..text7` take 0 args. */
                } else if (!Q_stricmp(token, "q3map_flare")) {
                    /* Syntax: q3map_flare <shader>. Stock Q3 uses this
                     * as a compile-time hint for the map compiler, which
                     * then emits MST_FLARE BSP surfaces. We also pick it
                     * up here so maps that shipped without baked flares
                     * still render them at runtime. Texture name is
                     * discarded — we use gfx/misc/flare globally. */
                    (void)COM_ParseExt(&p, qfalse);
                    gotFlare = qtrue;
                } else if (!Q_stricmp(token, "fogparms") || !Q_stricmp(token, "fogParms")) {
                    const char *t = COM_ParseExt(&p, qfalse);
                    if (!Q_stricmp(t, "(")) {
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogColor[0] = (float)atof(t);
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogColor[1] = (float)atof(t);
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogColor[2] = (float)atof(t);
                        (void)COM_ParseExt(&p, qfalse);
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogDistance = (float)atof(t);
                    } else {
                        if (t[0]) fogColor[0] = (float)atof(t);
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogColor[1] = (float)atof(t);
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogColor[2] = (float)atof(t);
                        t = COM_ParseExt(&p, qfalse); if (t[0]) fogDistance = (float)atof(t);
                        (void)COM_ParseExt(&p, qfalse);
                    }
                    NormalizeFogColorChannels(shaderName, fogColor);
                    gotFog = qtrue;
                    cleanGraph.fogColor[0] = fogColor[0];
                    cleanGraph.fogColor[1] = fogColor[1];
                    cleanGraph.fogColor[2] = fogColor[2];
                    cleanGraph.fogDistance = fogDistance;
                    /* Task #19 diagnostic: parse-site ground truth in
                     * q3_diag.log — exactly what color/distance each
                     * fogparms resolved to, one line per definition. */
                    MetalTelemetryPrintf("metal_fog", PRINT_ALL,
                        "[Q3-FOG] parsed fogparms shader='%s' color=(%.3f,%.3f,%.3f) dist=%.0f\n",
                        shaderName, fogColor[0], fogColor[1], fogColor[2], fogDistance);
                    /* Author-typo guard: NormalizeFogColorChannels() handles
                     * percentage/byte-style values. Anything still above
                     * range is genuinely suspicious and should surface. */
                    if (fogColor[0] > 1.5f || fogColor[1] > 1.5f || fogColor[2] > 1.5f) {
                        MetalTelemetryPrintf("metal_fog", PRINT_ALL,
                            "[Q3-FOG] WARN out-of-range fog channel shader='%s' raw=(%.3f,%.3f,%.3f)\n",
                            shaderName, fogColor[0], fogColor[1], fogColor[2]);
                    }
                }
                continue;
            }

            {
                if (!Q_stricmp(token, "map") || !Q_stricmp(token, "clampmap")) {
                    /* Q3 shader scripts distinguish `map` (repeat wrap) from
                     * `clampmap` (clamp-to-edge wrap). Reference ioquake3
                     * sets bundle->wrapClampMode = WRAP_CLAMP for clampmap
                     * and WRAP_REPEAT (default 0) for map. Threading this
                     * per-stage lets the Swift draw loop pick the right
                     * MTLSamplerState — dlight projection discs, HUD
                     * elements, and `clampmap` decorations get clamp;
                     * environment-mapped chrome shells (quad damage),
                     * tiled detail textures, and standard `map` stages
                     * get repeat. */
                    int isClampMap = !Q_stricmp(token, "clampmap");
                    if (cleanStage != NULL) {
                        cleanStage->wrapClampMode = (uint32_t)(isClampMap ? 1 : 0);
                    }
                    token = COM_ParseExt(&p, qfalse);
                    if (token[0]) {
                        if (!Q_stricmp(token, "$lightmap")) {
                            cur.useLightmap = 1;
                            if (cleanStage != NULL) {
                                cleanStage->isLightmap = 1;
                                cleanStage->tcGen = Q3C_TCGEN_LIGHTMAP;
                            }
                            gotLightmapStage = qtrue;
                        } else if (cur.mapPath[0] == '\0') {
                            Q_strncpyz(cur.mapPath, token, sizeof(cur.mapPath));
                            if (cleanStage != NULL) {
                                Q_strncpyz(cleanStage->image, token, sizeof(cleanStage->image));
                            }
                        }
                    }
                } else if (!Q_stricmp(token, "animMap") || !Q_stricmp(token, "animmap")) {
                    token = COM_ParseExt(&p, qfalse);
                    cur.animFps = (float)atof(token);
                    cur.animFrameCount = 0;
                    if (cleanStage != NULL) {
                        cleanStage->animFrequency = cur.animFps;
                        cleanStage->animFrameCount = 0;
                    }
                    while (1) {
                        token = COM_ParseExt(&p, qfalse);
                        if (!token[0]) break;
                        if (token[0] == '$') continue;
                        if (cur.animFrameCount >= METAL_ANIMMAP_MAX_FRAMES) continue;
                        Q_strncpyz(cur.animFrames[cur.animFrameCount], token, MAX_QPATH);
                        if (cleanStage != NULL &&
                            cleanStage->animFrameCount < Q3C_MAX_ANIM_FRAMES) {
                            Q_strncpyz(cleanStage->animFrames[cleanStage->animFrameCount],
                                       token,
                                       sizeof(cleanStage->animFrames[0]));
                            cleanStage->animFrameCount += 1;
                        }
                        cur.animFrameCount += 1;
                    }
                    if (cur.animFrameCount > 0) {
                        Q_strncpyz(cur.mapPath, cur.animFrames[0], sizeof(cur.mapPath));
                        if (cleanStage != NULL) {
                            Q_strncpyz(cleanStage->image,
                                       cleanStage->animFrames[0],
                                       sizeof(cleanStage->image));
                        }
                        gotAnim = qtrue;
                        if (animFrameCount == 0) {
                            int af;
                            animFps = cur.animFps;
                            animFrameCount = cur.animFrameCount;
                            for (af = 0; af < animFrameCount; ++af) {
                                Q_strncpyz(animFrames[af], cur.animFrames[af], MAX_QPATH);
                            }
                        }
                    }
                } else if (!Q_stricmp(token, "tcGen") || !Q_stricmp(token, "tcgen")) {
                    /* Per-stage tcGen. Only the stage that declares the
                     * directive gets the flag; sibling stages stay at base.
                     * Modes: 0=base (default), 1=environment, 2=vector.
                     * Vector takes two parenthesized vec3 arguments and
                     * computes UV per-fragment as dot(worldPos, vec[0..1]).
                     * Matches ioq3 ParseStage / RB_CalcTexCoords TCGEN_VECTOR. */
                    char modeBuf[MAX_TOKEN_CHARS];
                    Q_strncpyz(modeBuf, COM_ParseExt(&p, qfalse), sizeof(modeBuf));
                    if (modeBuf[0] && (!Q_stricmp(modeBuf, "environment") ||
                                       !Q_stricmp(modeBuf, "env"))) {
                        cur.tcGen = 1;
                        if (cleanStage != NULL) {
                            cleanStage->tcGen = Q3C_TCGEN_ENVIRONMENT_MAPPED;
                        }
                        tcGenEnv = qtrue;
                    } else if (modeBuf[0] && !Q_stricmp(modeBuf, "vector")) {
                        /* Syntax: tcGen vector ( x y z ) ( x y z )
                         * 10 tokens after 'vector': '(' x y z ')' '(' x y z ')'.
                         * Copy each numeric token before parsing the next
                         * because COM_ParseExt aliases its static buffer.
                         * Validate paren tokens; if a paren is missing the
                         * shader is malformed — bail without committing the
                         * mode so we don't desync the parser stream. */
                        float vecs[2][3] = {{0}};
                        qboolean ok = qtrue;
                        for (int vec = 0; ok && vec < 2; ++vec) {
                            char openBuf[MAX_TOKEN_CHARS];
                            Q_strncpyz(openBuf, COM_ParseExt(&p, qfalse), sizeof(openBuf));
                            if (openBuf[0] != '(') { ok = qfalse; break; }
                            for (int comp = 0; ok && comp < 3; ++comp) {
                                char numBuf[MAX_TOKEN_CHARS];
                                Q_strncpyz(numBuf, COM_ParseExt(&p, qfalse), sizeof(numBuf));
                                if (!numBuf[0] || numBuf[0] == '(' || numBuf[0] == ')') {
                                    ok = qfalse; break;
                                }
                                vecs[vec][comp] = (float)atof(numBuf);
                            }
                            if (!ok) break;
                            char closeBuf[MAX_TOKEN_CHARS];
                            Q_strncpyz(closeBuf, COM_ParseExt(&p, qfalse), sizeof(closeBuf));
                            if (closeBuf[0] != ')') { ok = qfalse; break; }
                        }
                        if (ok) {
                            cur.tcGenVec0[0] = vecs[0][0];
                            cur.tcGenVec0[1] = vecs[0][1];
                            cur.tcGenVec0[2] = vecs[0][2];
                            cur.tcGenVec0[3] = 0.0f;
                            cur.tcGenVec1[0] = vecs[1][0];
                            cur.tcGenVec1[1] = vecs[1][1];
                            cur.tcGenVec1[2] = vecs[1][2];
                            cur.tcGenVec1[3] = 0.0f;
                            cur.tcGen = 2;
                            if (cleanStage != NULL) {
                                cleanStage->tcGen = Q3C_TCGEN_VECTOR;
                                cleanStage->tcGenVectors[0][0] = vecs[0][0];
                                cleanStage->tcGenVectors[0][1] = vecs[0][1];
                                cleanStage->tcGenVectors[0][2] = vecs[0][2];
                                cleanStage->tcGenVectors[1][0] = vecs[1][0];
                                cleanStage->tcGenVectors[1][1] = vecs[1][1];
                                cleanStage->tcGenVectors[1][2] = vecs[1][2];
                            }
                            /* One-shot per-shader audit so we know which
                             * surfaces actually exercise the vector path
                             * in a capture run. Bounded to 16 unique
                             * shader names. */
                            static char s_tcGenVecSeen[16][MAX_QPATH];
                            static int s_tcGenVecCount = 0;
                            int dup = 0;
                            for (int j = 0; j < s_tcGenVecCount; ++j) {
                                if (!Q_stricmp(s_tcGenVecSeen[j], shaderName)) { dup = 1; break; }
                            }
                            if (!dup && s_tcGenVecCount < 16) {
                                Q_strncpyz(s_tcGenVecSeen[s_tcGenVecCount++],
                                           shaderName, sizeof(s_tcGenVecSeen[0]));
                                ri.Printf(PRINT_ALL,
                                    "[tcgen-vec] '%s' v0=(%g %g %g) v1=(%g %g %g)\n",
                                    shaderName,
                                    vecs[0][0], vecs[0][1], vecs[0][2],
                                    vecs[1][0], vecs[1][1], vecs[1][2]);
                            }
                        } else {
                            ri.Printf(PRINT_WARNING,
                                "Metal shader: malformed tcGen vector in '%s' — skipping\n",
                                shaderName);
                        }
                    }
                } else if (!Q_stricmp(token, "blendFunc") || !Q_stricmp(token, "blendfunc")) {
                    /* COM_ParseExt returns a pointer into a shared static
                     * buffer that the next call overwrites. Capture src
                     * into a local BEFORE parsing dst — otherwise src and
                     * dst end up pointing at the same (dst) token and
                     * BlendModeFromTokens sees (dst,dst). That silently
                     * mis-routed GL_ZERO/GL_ONE_MINUS_SRC_COLOR decals
                     * (bullet_mrk, markShadow, burn_med_mrk, hole_lg_mrk)
                     * to filter instead of subtract. */
                    char srcCopy[MAX_TOKEN_CHARS];
                    const char *srcTok = COM_ParseExt(&p, qfalse);
                    Q_strncpyz(srcCopy, srcTok, sizeof(srcCopy));
                    const char *dst = COM_ParseExt(&p, qfalse);
                    if (srcCopy[0]) {
                        cur.blendMode = BlendModeFromTokens(srcCopy, dst);
                        cur.rawSrcBlend = GLBlendFactorFromToken(srcCopy);
                        cur.rawDstBlend = GLBlendDstFromTokens(srcCopy, dst);
                        cur.depthWrite = 0;
                        if (cleanStage != NULL) {
                            cleanStage->srcBlend = cur.rawSrcBlend;
                            cleanStage->dstBlend = cur.rawDstBlend;
                            cleanStage->depthWrite = 0;
                        }
                    }
                } else if (!Q_stricmp(token, "alphaFunc") || !Q_stricmp(token, "alphafunc")) {
                    token = COM_ParseExt(&p, qfalse);
                    if (!Q_stricmp(token, "GT0")) cur.alphaFunc = 1;
                    else if (!Q_stricmp(token, "GE128")) cur.alphaFunc = 2;
                    else if (!Q_stricmp(token, "LT128")) cur.alphaFunc = 3;
                    if (cleanStage != NULL) {
                        cleanStage->alphaFunc = (uint32_t)cur.alphaFunc;
                    }
                } else if (!Q_stricmp(token, "depthWrite") || !Q_stricmp(token, "depthwrite")) {
                    /* Explicit Q3 keyword that overrides the default
                     * depth-mask-off behavior for blended stages. ioq3
                     * tr_shader.c sets GLS_DEPTHMASK_TRUE here; Quake3e
                     * propagates as `depthWriteEnable = (state_bits &
                     * GLS_DEPTHMASK_TRUE) != 0`. Our renderer uses this
                     * flag to pick a depth-write-ON depth-stencil state
                     * even on filter/alpha/additive passes. No arg. */
                    cur.depthWrite = 1;
                    if (cleanStage != NULL) {
                        cleanStage->depthWrite = 1;
                    }
                } else if (!Q_stricmp(token, "rgbGen") || !Q_stricmp(token, "rgbgen")) {
                    token = COM_ParseExt(&p, qfalse);
                    cur.rgbGenExplicit = 1;
                    if (!Q_stricmp(token, "vertex")) cur.rgbGen = 1;
                    else if (!Q_stricmp(token, "exactVertex") ||
                             !Q_stricmp(token, "exactvertex")) cur.rgbGen = 1;
                    else if (!Q_stricmp(token, "lightingDiffuse") ||
                             !Q_stricmp(token, "lightingdiffuse")) cur.rgbGen = 2;
                    else if (!Q_stricmp(token, "wave")) cur.rgbGen = 3;
                    /* entity: refEntity_t.shaderRGBA → fragment multiplies
                     * texel.rgb by uniforms.entityColor.rgb (un-Lambert'd
                     * — distinct from the per-vertex color path which has
                     * Lambert diffuse already baked in). */
                    else if (!Q_stricmp(token, "entity")) cur.rgbGen = 5;
                    /* oneMinusEntity: 1.0 - entity rgba. Used by some
                     * fade-in / inverse-tint stages (e.g. teleport flicker). */
                    else if (!Q_stricmp(token, "oneMinusEntity") ||
                             !Q_stricmp(token, "oneminusentity")) cur.rgbGen = 6;
                    else cur.rgbGen = 0;
                    if (!Q_stricmp(token, "wave")) {
                        /* Copy tokens to locals — COM_ParseExt returns a
                         * pointer into a shared static buffer. */
                        char funcBuf[MAX_TOKEN_CHARS], baseBuf[MAX_TOKEN_CHARS];
                        char ampBuf[MAX_TOKEN_CHARS], phaseBuf[MAX_TOKEN_CHARS];
                        char freqBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(funcBuf, COM_ParseExt(&p, qfalse), sizeof(funcBuf));
                        Q_strncpyz(baseBuf, COM_ParseExt(&p, qfalse), sizeof(baseBuf));
                        Q_strncpyz(ampBuf, COM_ParseExt(&p, qfalse), sizeof(ampBuf));
                        Q_strncpyz(phaseBuf, COM_ParseExt(&p, qfalse), sizeof(phaseBuf));
                        Q_strncpyz(freqBuf, COM_ParseExt(&p, qfalse), sizeof(freqBuf));
                        if (funcBuf[0]) {
                            if (!Q_stricmp(funcBuf, "sin")) cur.rgbWaveFunc = 1;
                            else if (!Q_stricmp(funcBuf, "triangle")) cur.rgbWaveFunc = 2;
                            else if (!Q_stricmp(funcBuf, "square")) cur.rgbWaveFunc = 3;
                            else if (!Q_stricmp(funcBuf, "sawtooth")) cur.rgbWaveFunc = 4;
                            else if (!Q_stricmp(funcBuf, "inversesawtooth") ||
                                     !Q_stricmp(funcBuf, "inverseSawtooth")) cur.rgbWaveFunc = 5;
                            else if (!Q_stricmp(funcBuf, "noise")) cur.rgbWaveFunc = 6;
                            else cur.rgbWaveFunc = 1;
                        }
                        if (baseBuf[0]) cur.rgbWaveBase = (float)atof(baseBuf);
                        if (ampBuf[0]) cur.rgbWaveAmp = (float)atof(ampBuf);
                        if (phaseBuf[0]) cur.rgbWavePhase = (float)atof(phaseBuf);
                        if (freqBuf[0]) cur.rgbWaveFreq = (float)atof(freqBuf);
                        if (cleanStage != NULL) {
                            cleanStage->rgbGen = (uint32_t)cur.rgbGen;
                            cleanStage->rgbWave[0] = cur.rgbWaveBase;
                            cleanStage->rgbWave[1] = cur.rgbWaveAmp;
                            cleanStage->rgbWave[2] = cur.rgbWavePhase;
                            cleanStage->rgbWave[3] = cur.rgbWaveFreq;
                        }
                    } else if (!Q_stricmp(token, "const")) {
                        /* rgbGen const ( r g b ). Copy r/g/b to locals so
                         * the tokens survive subsequent COM_ParseExt calls. */
                        char rBuf[MAX_TOKEN_CHARS], gBuf[MAX_TOKEN_CHARS], bBuf[MAX_TOKEN_CHARS];
                        (void)COM_ParseExt(&p, qfalse); /* opening paren */
                        Q_strncpyz(rBuf, COM_ParseExt(&p, qfalse), sizeof(rBuf));
                        Q_strncpyz(gBuf, COM_ParseExt(&p, qfalse), sizeof(gBuf));
                        Q_strncpyz(bBuf, COM_ParseExt(&p, qfalse), sizeof(bBuf));
                        (void)COM_ParseExt(&p, qfalse); /* closing paren */
                        cur.rgbGen = 4;
                        cur.rgbConstColor[0] = rBuf[0] ? (float)atof(rBuf) : 1.0f;
                        cur.rgbConstColor[1] = gBuf[0] ? (float)atof(gBuf) : 1.0f;
                        cur.rgbConstColor[2] = bBuf[0] ? (float)atof(bBuf) : 1.0f;
                    }
                    if (cleanStage != NULL) {
                        cleanStage->rgbGen = (uint32_t)cur.rgbGen;
                    }
                    /* exactVertex / exactvertex / identity / vertex /
                     * lightingDiffuse / oneMinusVertex / oneMinusEntity /
                     * entity / lightingGrid take NO arguments. Consuming
                     * any tokens here desyncs the parser against the
                     * next shader's name — that's the bug that was
                     * stopping sfx.shader at fanfx (line 1117) and
                     * dropping ~230 downstream shaders including
                     * border11c / xmetalfloor_wall_5b / killblock_i4b. */
                } else if (!Q_stricmp(token, "alphaGen") || !Q_stricmp(token, "alphagen")) {
                    token = COM_ParseExt(&p, qfalse);
                    if (!Q_stricmp(token, "vertex")) cur.alphaGen = 1;
                    else if (!Q_stricmp(token, "wave")) cur.alphaGen = 3;
                    else if (!Q_stricmp(token, "const")) cur.alphaGen = 4;
                    /* entity: use refEntity_t.shaderRGBA[3] directly — drives
                     * fade animations on gibs, rocket explosions, plasma
                     * trails (cgame ramps the alpha down each frame). */
                    else if (!Q_stricmp(token, "entity")) cur.alphaGen = 5;
                    else if (!Q_stricmp(token, "oneMinusEntity") ||
                             !Q_stricmp(token, "oneminusentity")) cur.alphaGen = 6;
                    else cur.alphaGen = 0;
                    if (!Q_stricmp(token, "wave")) {
                        /* See rgbGen wave: COM_ParseExt aliases into a
                         * shared static buffer; copy to locals. */
                        char funcBuf[MAX_TOKEN_CHARS], baseBuf[MAX_TOKEN_CHARS];
                        char ampBuf[MAX_TOKEN_CHARS], phaseBuf[MAX_TOKEN_CHARS];
                        char freqBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(funcBuf, COM_ParseExt(&p, qfalse), sizeof(funcBuf));
                        Q_strncpyz(baseBuf, COM_ParseExt(&p, qfalse), sizeof(baseBuf));
                        Q_strncpyz(ampBuf, COM_ParseExt(&p, qfalse), sizeof(ampBuf));
                        Q_strncpyz(phaseBuf, COM_ParseExt(&p, qfalse), sizeof(phaseBuf));
                        Q_strncpyz(freqBuf, COM_ParseExt(&p, qfalse), sizeof(freqBuf));
                        if (funcBuf[0]) {
                            if (!Q_stricmp(funcBuf, "sin")) cur.alphaWaveFunc = 1;
                            else if (!Q_stricmp(funcBuf, "triangle")) cur.alphaWaveFunc = 2;
                            else if (!Q_stricmp(funcBuf, "square")) cur.alphaWaveFunc = 3;
                            else if (!Q_stricmp(funcBuf, "sawtooth")) cur.alphaWaveFunc = 4;
                            else if (!Q_stricmp(funcBuf, "inversesawtooth") ||
                                     !Q_stricmp(funcBuf, "inverseSawtooth")) cur.alphaWaveFunc = 5;
                            else if (!Q_stricmp(funcBuf, "noise")) cur.alphaWaveFunc = 6;
                            else cur.alphaWaveFunc = 1;
                        }
                        if (baseBuf[0]) cur.alphaWaveBase = (float)atof(baseBuf);
                        if (ampBuf[0]) cur.alphaWaveAmp = (float)atof(ampBuf);
                        if (phaseBuf[0]) cur.alphaWavePhase = (float)atof(phaseBuf);
                        if (freqBuf[0]) cur.alphaWaveFreq = (float)atof(freqBuf);
                        if (cleanStage != NULL) {
                            cleanStage->alphaGen = (uint32_t)cur.alphaGen;
                            cleanStage->alphaWave[0] = cur.alphaWaveBase;
                            cleanStage->alphaWave[1] = cur.alphaWaveAmp;
                            cleanStage->alphaWave[2] = cur.alphaWavePhase;
                            cleanStage->alphaWave[3] = cur.alphaWaveFreq;
                        }
                    } else if (!Q_stricmp(token, "const")) {
                        /* alphaGen const <value>: fixed alpha channel. */
                        const char *vTok = COM_ParseExt(&p, qfalse);
                        cur.alphaConst = (vTok && vTok[0]) ? (float)atof(vTok) : 1.0f;
                    } else if (!Q_stricmp(token, "portal")) {
                        const char *range = COM_ParseExt(&p, qfalse);
                        cur.alphaGen = 7;
                        cur.alphaConst = (range && range[0]) ? (float)atof(range) : 256.0f;
                        if (!isfinite(cur.alphaConst) || cur.alphaConst <= 0) cur.alphaConst = 256.0f;
                    }
                    if (cleanStage != NULL) {
                        cleanStage->alphaGen = (uint32_t)cur.alphaGen;
                    }
                } else if (!Q_stricmp(token, "tcMod") || !Q_stricmp(token, "tcmod")) {
                    token = COM_ParseExt(&p, qfalse);
                    if (token[0] && !Q_stricmp(token, "scroll")) {
                        /* Copy tokens — COM_ParseExt aliases its static buffer. */
                        char sBuf[MAX_TOKEN_CHARS], tBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(sBuf, COM_ParseExt(&p, qfalse), sizeof(sBuf));
                        Q_strncpyz(tBuf, COM_ParseExt(&p, qfalse), sizeof(tBuf));
                        if (sBuf[0] && tBuf[0] && cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 1;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(sBuf);
                            cur.tcMods[cur.tcModCount].params[1] = (float)atof(tBuf);
                            cur.tcMods[cur.tcModCount].params[2] = 0.0f;
                            cur.tcMods[cur.tcModCount].params[3] = 0.0f;
                            if (cleanStage != NULL) {
                                float args[2] = {
                                    cur.tcMods[cur.tcModCount].params[0],
                                    cur.tcMods[cur.tcModCount].params[1]
                                };
                                Q3cShaderStage_AddTcMod(cleanStage, Q3C_TCMOD_SCROLL, args, 2);
                            }
                            cur.tcModCount += 1;
                        }
                    } else if (token[0] && !Q_stricmp(token, "scale")) {
                        char sBuf[MAX_TOKEN_CHARS], tBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(sBuf, COM_ParseExt(&p, qfalse), sizeof(sBuf));
                        Q_strncpyz(tBuf, COM_ParseExt(&p, qfalse), sizeof(tBuf));
                        if (sBuf[0] && tBuf[0] && cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 4;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(sBuf);
                            cur.tcMods[cur.tcModCount].params[1] = (float)atof(tBuf);
                            cur.tcMods[cur.tcModCount].params[2] = 0.0f;
                            cur.tcMods[cur.tcModCount].params[3] = 0.0f;
                            if (cleanStage != NULL) {
                                float args[2] = {
                                    cur.tcMods[cur.tcModCount].params[0],
                                    cur.tcMods[cur.tcModCount].params[1]
                                };
                                Q3cShaderStage_AddTcMod(cleanStage, Q3C_TCMOD_SCALE, args, 2);
                            }
                            cur.tcModCount += 1;
                        }
                    } else if (token[0] && !Q_stricmp(token, "turb")) {
                        char baseBuf[MAX_TOKEN_CHARS], ampBuf[MAX_TOKEN_CHARS];
                        char phaseBuf[MAX_TOKEN_CHARS], freqBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(baseBuf, COM_ParseExt(&p, qfalse), sizeof(baseBuf));
                        Q_strncpyz(ampBuf, COM_ParseExt(&p, qfalse), sizeof(ampBuf));
                        Q_strncpyz(phaseBuf, COM_ParseExt(&p, qfalse), sizeof(phaseBuf));
                        Q_strncpyz(freqBuf, COM_ParseExt(&p, qfalse), sizeof(freqBuf));
                        (void)baseBuf;
                        if (ampBuf[0] && phaseBuf[0] && freqBuf[0] && cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 5;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(ampBuf);
                            cur.tcMods[cur.tcModCount].params[1] = (float)atof(freqBuf);
                            cur.tcMods[cur.tcModCount].params[2] = (float)atof(phaseBuf);
                            cur.tcMods[cur.tcModCount].params[3] = 0.0f;
                            if (cleanStage != NULL) {
                                float args[4] = {
                                    (float)atof(baseBuf),
                                    cur.tcMods[cur.tcModCount].params[0],
                                    cur.tcMods[cur.tcModCount].params[2],
                                    cur.tcMods[cur.tcModCount].params[1]
                                };
                                Q3cShaderStage_AddTcMod(cleanStage, Q3C_TCMOD_TURB, args, 4);
                            }
                            cur.tcModCount += 1;
                        }
                    } else if (token[0] && !Q_stricmp(token, "rotate")) {
                        const char *speedTok = COM_ParseExt(&p, qfalse);
                        if (speedTok[0] && cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 3;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(speedTok);
                            cur.tcMods[cur.tcModCount].params[1] = 0.0f;
                            cur.tcMods[cur.tcModCount].params[2] = 0.0f;
                            cur.tcMods[cur.tcModCount].params[3] = 0.0f;
                            if (cleanStage != NULL) {
                                float args[1] = { cur.tcMods[cur.tcModCount].params[0] };
                                Q3cShaderStage_AddTcMod(cleanStage, Q3C_TCMOD_ROTATE, args, 1);
                            }
                            cur.tcModCount += 1;
                        }
                    } else if (token[0] && !Q_stricmp(token, "stretch")) {
                        /* Syntax: tcmod stretch <func> <base> <amp> <phase> <freq>
                         * Scope is GF_SIN only (the overwhelming common case —
                         * stretch is used for pulse-zoom on powerups). Type=6
                         * is our encoding; params = (base, amp, phase, freq).
                         * Mirrors RB_CalcStretchTexCoords + RB_CalcTransformTexCoords. */
                        char funcBuf[MAX_TOKEN_CHARS], baseBuf[MAX_TOKEN_CHARS];
                        char ampBuf[MAX_TOKEN_CHARS], phaseBuf[MAX_TOKEN_CHARS];
                        char freqBuf[MAX_TOKEN_CHARS];
                        Q_strncpyz(funcBuf, COM_ParseExt(&p, qfalse), sizeof(funcBuf));
                        Q_strncpyz(baseBuf, COM_ParseExt(&p, qfalse), sizeof(baseBuf));
                        Q_strncpyz(ampBuf, COM_ParseExt(&p, qfalse), sizeof(ampBuf));
                        Q_strncpyz(phaseBuf, COM_ParseExt(&p, qfalse), sizeof(phaseBuf));
                        Q_strncpyz(freqBuf, COM_ParseExt(&p, qfalse), sizeof(freqBuf));
                        if (funcBuf[0] && Q_stricmp(funcBuf, "sin")) {
                            cur.unsupportedRTStretchWave = 1;
                        }
                        /* GF_SIN only — func token consumed but not encoded. */
                        if (funcBuf[0] && baseBuf[0] && ampBuf[0] &&
                            phaseBuf[0] && freqBuf[0] &&
                            cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 6;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(baseBuf);
                            cur.tcMods[cur.tcModCount].params[1] = (float)atof(ampBuf);
                            cur.tcMods[cur.tcModCount].params[2] = (float)atof(phaseBuf);
                            cur.tcMods[cur.tcModCount].params[3] = (float)atof(freqBuf);
                            if (cleanStage != NULL) {
                                float args[5] = {
                                    0.0f,
                                    cur.tcMods[cur.tcModCount].params[0],
                                    cur.tcMods[cur.tcModCount].params[1],
                                    cur.tcMods[cur.tcModCount].params[2],
                                    cur.tcMods[cur.tcModCount].params[3]
                                };
                                Q3cShaderStage_AddTcMod(cleanStage, Q3C_TCMOD_STRETCH, args, 5);
                            }
                            cur.tcModCount += 1;
                        }
                    } else if (token[0] && !Q_stricmp(token, "transform")) {
                        char m00[MAX_TOKEN_CHARS], m01[MAX_TOKEN_CHARS];
                        char m10[MAX_TOKEN_CHARS], m11[MAX_TOKEN_CHARS];
                        char t0[MAX_TOKEN_CHARS], t1[MAX_TOKEN_CHARS];
                        Q_strncpyz(m00, COM_ParseExt(&p, qfalse), sizeof(m00));
                        Q_strncpyz(m01, COM_ParseExt(&p, qfalse), sizeof(m01));
                        Q_strncpyz(m10, COM_ParseExt(&p, qfalse), sizeof(m10));
                        Q_strncpyz(m11, COM_ParseExt(&p, qfalse), sizeof(m11));
                        Q_strncpyz(t0, COM_ParseExt(&p, qfalse), sizeof(t0));
                        Q_strncpyz(t1, COM_ParseExt(&p, qfalse), sizeof(t1));
                        if (m00[0] && m01[0] && m10[0] && m11[0] &&
                            cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 7;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(m00);
                            cur.tcMods[cur.tcModCount].params[1] = (float)atof(m01);
                            cur.tcMods[cur.tcModCount].params[2] = (float)atof(m10);
                            cur.tcMods[cur.tcModCount].params[3] = (float)atof(m11);
                            if (cleanStage != NULL) {
                                float args[6] = {
                                    cur.tcMods[cur.tcModCount].params[0],
                                    cur.tcMods[cur.tcModCount].params[1],
                                    cur.tcMods[cur.tcModCount].params[2],
                                    cur.tcMods[cur.tcModCount].params[3],
                                    t0[0] ? (float)atof(t0) : 0.0f,
                                    t1[0] ? (float)atof(t1) : 0.0f
                                };
                                Q3cShaderStage_AddTcMod(cleanStage, Q3C_TCMOD_TRANSFORM, args, 6);
                            }
                            cur.tcModCount += 1;
                        }
                        if (t0[0] && t1[0] && cur.tcModCount < Q3_MAX_TCMODS) {
                            cur.tcMods[cur.tcModCount].type = 8;
                            cur.tcMods[cur.tcModCount].params[0] = (float)atof(t0);
                            cur.tcMods[cur.tcModCount].params[1] = (float)atof(t1);
                            cur.tcMods[cur.tcModCount].params[2] = 0.0f;
                            cur.tcMods[cur.tcModCount].params[3] = 0.0f;
                            cur.tcModCount += 1;
                        }
                    }
                }
            }
        }

        {
            char shaderMapPath[MAX_QPATH];
            int s;
            shaderMapPath[0] = '\0';
            for (s = 0; s < stagesCount; ++s) {
                if (stages[s].mapPath[0] != '\0' && !stages[s].useLightmap) {
                    Q_strncpyz(shaderMapPath, stages[s].mapPath, sizeof(shaderMapPath));
                    break;
                }
            }
            if (gotAnim && animFrameCount > 0) {
                ShaderMap_RegisterAnimated(shaderName, animFrames, animFrameCount, animFps, tcGenEnv);
            } else {
                ShaderMap_Register(shaderName, shaderMapPath, tcGenEnv);
            }
        }

        if (s_shaderMapCount > 0) {
            metalShaderMap_t *last = &s_shaderMap[s_shaderMapCount - 1];
            if (!Q_stricmp(last->shaderName, shaderName)) {
                int s;
                Com_Memset(last->stages, 0, sizeof(last->stages));
                for (s = 0; s < Q3_MAX_STAGES; ++s) {
                    last->stages[s] = stages[s];
                }
                last->stageCount = stagesCount;
                last->cullMode = cullMode;
                last->polygonOffset = gotPolygonOffset;
                /* STEP 6: stamp the shader's cullMode onto every stage
                 * so AddWorldDrawStage's single-pointer copy carries
                 * everything Swift needs to choose a cull state. Same
                 * for the top-level deformVertexes wave parameters —
                 * deform is shader-wide in Q3 but our pipeline reads
                 * per-stage. */
                for (s = 0; s < last->stageCount; ++s) {
                    last->stages[s].cullMode = cullMode;
                    last->stages[s].deformWaveFunc  = deformWaveFunc;
                    last->stages[s].deformWaveDiv   = deformWaveDiv;
                    last->stages[s].deformWaveBase  = deformWaveBase;
                    last->stages[s].deformWaveAmp   = deformWaveAmp;
                    last->stages[s].deformWavePhase = deformWavePhase;
                    last->stages[s].deformWaveFreq  = deformWaveFreq;
                    last->stages[s].deformMoveFunc  = deformMoveFunc;
                    last->stages[s].deformMoveVector[0] = deformMoveVector[0];
                    last->stages[s].deformMoveVector[1] = deformMoveVector[1];
                    last->stages[s].deformMoveVector[2] = deformMoveVector[2];
                    last->stages[s].deformMoveBase  = deformMoveBase;
                    last->stages[s].deformMoveAmp   = deformMoveAmp;
                    last->stages[s].deformMovePhase = deformMovePhase;
                    last->stages[s].deformMoveFreq  = deformMoveFreq;
                    last->stages[s].deformBulgeWidth  = deformBulgeWidth;
                    last->stages[s].deformBulgeHeight = deformBulgeHeight;
                    last->stages[s].deformBulgeSpeed  = deformBulgeSpeed;
                    last->stages[s].autospriteMode  = topAutospriteMode;
                    last->stages[s].pbrRoughness = last->pbrRoughness;
                    last->stages[s].pbrMetallic = last->pbrMetallic;
                }
                last->isPortal = gotPortal;
                last->hasFog = gotFog;
                last->hasLightmapStage = gotLightmapStage;
                last->hasFlare = gotFlare;
                last->isSky = gotSky;
                last->isNoDraw = gotNoDraw;
                /* === [METAL-SHADER] PC-port comparison instrumentation ====
                 * Mirrors the [QE-SHADER] dump baked into Quake3e's
                 * renderer/tr_shader.c FinishShader (see Q2_too_ios
                 * project notes 2026-06-02). Filtered to powerup-shell
                 * family so we can diff our parsed state against PC
                 * reference line-by-line.
                 *
                 * Output goes BOTH to ri.Printf (→ NSLog → Console.app)
                 * AND to a fixed sandbox file the user can pull via
                 *   xcrun devicectl device copy from ... Documents/baseq3/metalshader.log
                 * because iOS 18+ broke idevicesyslog (Apple restricted
                 * the syslog stream path libimobiledevice uses). The
                 * file is reopened in append mode each shader so
                 * partial captures survive a crash. */
                {
                    const char *qname = last->shaderName;
                    int isShell = (qname && qname[0] &&
                                   (Q_stristr(qname, "powerup") ||
                                    Q_stristr(qname, "quad")    ||
                                    Q_stristr(qname, "regen")   ||
                                    Q_stristr(qname, "battle")  ||
                                    Q_stristr(qname, "invuln")  ||
                                    Q_stristr(qname, "haste"))) ? 1 : 0;
                    if (isShell) {
                        /* File mirror via plain stdio + $HOME-resolved
                         * sandbox path. The iOS app sandbox sets HOME to
                         * the app's container, so this writes to
                         *   <container>/Documents/baseq3/metalshader.log
                         * which is exactly the path we pull via
                         *   xcrun devicectl device copy from ... \
                         *     --source Documents/baseq3/metalshader.log
                         * Append mode means a single demo session can
                         * accumulate dumps across multiple shader registrations
                         * (powerups + battle + regen + ...). FS_WriteFile
                         * from refimport_t is all-or-nothing so this
                         * direct stdio path is simpler. */
                        static FILE *s_metalShaderLogFP = NULL;
                        if (s_metalShaderLogFP == NULL) {
                            const char *home = getenv("HOME");
                            if (home != NULL && home[0]) {
                                char path[1024];
                                Com_sprintf(path, sizeof(path),
                                            "%s/Documents/baseq3/metalshader.log", home);
                                s_metalShaderLogFP = fopen(path, "a");
                            }
                        }
                        if (s_metalShaderLogFP != NULL) {
                            int sl, tm;
                            fprintf(s_metalShaderLogFP,
                                "[METAL-SHADER] name='%s' stages=%d deformWaveFunc=%d\n",
                                qname, last->stageCount, deformWaveFunc);
                            if (deformWaveFunc != 0) {
                                float spread = (deformWaveDiv != 0.0f) ? (1.0f / deformWaveDiv) : 0.0f;
                                fprintf(s_metalShaderLogFP,
                                    "[METAL-SHADER]   deform={WAVE base=%.3f amp=%.3f phase=%.3f freq=%.3f spread=%.3f fn=%d}\n",
                                    deformWaveBase, deformWaveAmp, deformWavePhase,
                                    deformWaveFreq, spread, deformWaveFunc);
                            }
                            for (sl = 0; sl < last->stageCount; ++sl) {
                                const Q3MetalStage *st = &last->stages[sl];
                                const char *tcGenName = "?";
                                switch (st->tcGen) {
                                    case 0: tcGenName = "TEXTURE"; break;
                                    case 1: tcGenName = "ENVIRONMENT"; break;
                                    case 2: tcGenName = "VECTOR"; break;
                                }
                                fprintf(s_metalShaderLogFP,
                                    "[METAL-SHADER]   stage[%d] blendMode=%d srcBlend=0x%x dstBlend=0x%x tcGen=%s tcMods=%d rgbGen=%d alphaGen=%d\n",
                                    sl, st->blendMode, st->rawSrcBlend, st->rawDstBlend,
                                    tcGenName, st->tcModCount,
                                    st->rgbGen, st->alphaGen);
                                for (tm = 0; tm < st->tcModCount && tm < Q3_MAX_TCMODS; ++tm) {
                                    const Q3TcMod *m = &st->tcMods[tm];
                                    const char *tmName = "?";
                                    switch (m->type) {
                                        case 1: tmName = "SCROLL"; break;
                                        case 2: tmName = "SCALE"; break;
                                        case 3: tmName = "ROTATE"; break;
                                        case 4: tmName = "STRETCH"; break;
                                        case 5: tmName = "TURB"; break;
                                        case 6: tmName = "ENTITY_TRANSLATE"; break;
                                        case 7: tmName = "TRANSFORM"; break;
                                    }
                                    fprintf(s_metalShaderLogFP,
                                        "[METAL-SHADER]     tcMod[%d]={%s p=(%.3f,%.3f,%.3f,%.3f)}\n",
                                        tm, tmName, m->params[0], m->params[1],
                                        m->params[2], m->params[3]);
                                }
                            }
                            fflush(s_metalShaderLogFP);
                        }

                        int sl;
                        ri.Printf(PRINT_ALL,
                                  "[METAL-SHADER] name='%s' stages=%d deformWaveFunc=%d\n",
                                  qname, last->stageCount, deformWaveFunc);
                        if (deformWaveFunc != 0) {
                            float spread = (deformWaveDiv != 0.0f) ? (1.0f / deformWaveDiv) : 0.0f;
                            ri.Printf(PRINT_ALL,
                                      "[METAL-SHADER]   deform={WAVE base=%.3f amp=%.3f phase=%.3f freq=%.3f spread=%.3f fn=%d}\n",
                                      deformWaveBase, deformWaveAmp, deformWavePhase,
                                      deformWaveFreq, spread, deformWaveFunc);
                        }
                        for (sl = 0; sl < last->stageCount; ++sl) {
                            const Q3MetalStage *st = &last->stages[sl];
                            int tm;
                            const char *tcGenName = "?";
                            switch (st->tcGen) {
                                case 0: tcGenName = "TEXTURE"; break;
                                case 1: tcGenName = "ENVIRONMENT"; break;
                                case 2: tcGenName = "VECTOR"; break;
                            }
                            ri.Printf(PRINT_ALL,
                                      "[METAL-SHADER]   stage[%d] blendMode=%d srcBlend=0x%x dstBlend=0x%x tcGen=%s tcMods=%d rgbGen=%d alphaGen=%d\n",
                                      sl, st->blendMode, st->rawSrcBlend, st->rawDstBlend,
                                      tcGenName, st->tcModCount,
                                      st->rgbGen, st->alphaGen);
                            for (tm = 0; tm < st->tcModCount && tm < Q3_MAX_TCMODS; ++tm) {
                                const Q3TcMod *m = &st->tcMods[tm];
                                const char *tmName = "?";
                                switch (m->type) {
                                    case 1: tmName = "SCROLL"; break;
                                    case 2: tmName = "SCALE"; break;
                                    case 3: tmName = "ROTATE"; break;
                                    case 4: tmName = "STRETCH"; break;
                                    case 5: tmName = "TURB"; break;
                                    case 6: tmName = "ENTITY_TRANSLATE"; break;
                                    case 7: tmName = "TRANSFORM"; break;
                                }
                                ri.Printf(PRINT_ALL,
                                          "[METAL-SHADER]     tcMod[%d]={%s p=(%.3f,%.3f,%.3f,%.3f)}\n",
                                          tm, tmName,
                                          m->params[0], m->params[1],
                                          m->params[2], m->params[3]);
                            }
                        }
                    }
                }
                /* === end [METAL-SHADER] instrumentation ================== */
                /* [multi-stage-audit] one-shot print for any shader with
                 * stageCount >= 2. Bounded to first 32 unique shaders
                 * (deduped by shaderName). Lets us see exactly which
                 * world surfaces are multi-stage and what stages[]
                 * the parser captured for each — diagnostic for
                 * see-through floor / grate / lightmap-modulate cases. */
                /* One-shot diagnostic for any multi-stage shader.
                 * Bounded to 256 unique entries via dedupe seen-table —
                 * pak0 produces ~150 multi-stage shaders so the bound
                 * holds. Fires PRINT_DEVELOPER so default captures stay
                 * quiet; toggle with `\developer 1` to enable. Per-stage
                 * line includes mapPath/lm/blend/alpha/rgb/tcMods/depthW
                 * so future "is this shader parsed correctly?" questions
                 * can be answered from a log grep instead of a code dive. */
                if (s_worldMapAuditActive && last->stageCount >= 2) {
                    static char s_msaSeen[256][MAX_QPATH];
                    static int s_msaCount = 0;
                    int j, dup = 0;
                    for (j = 0; j < s_msaCount; ++j) {
                        if (!Q_stricmp(s_msaSeen[j], shaderName)) { dup = 1; break; }
                    }
                    if (!dup && s_msaCount < (int)(sizeof(s_msaSeen) / sizeof(s_msaSeen[0]))) {
                        Q_strncpyz(s_msaSeen[s_msaCount++], shaderName, MAX_QPATH);
                        ri.Printf(PRINT_DEVELOPER,
                            "[multi-stage-audit] '%s' stages=%d cull=%d\n",
                            shaderName, last->stageCount, (int)cullMode);
                        for (s = 0; s < last->stageCount; ++s) {
                            ri.Printf(PRINT_DEVELOPER,
                                "  s%d: map='%s' lm=%d blend=%d alpha=%d rgb=%d tcMods=%d depthW=%d\n",
                                s,
                                last->stages[s].mapPath[0] ? last->stages[s].mapPath : "(empty)",
                                (int)last->stages[s].useLightmap,
                                (int)last->stages[s].blendMode,
                                (int)last->stages[s].alphaFunc,
                                (int)last->stages[s].rgbGen,
                                (int)last->stages[s].tcModCount,
                                (int)last->stages[s].depthWrite);
                        }
                    }
                }
                if (gotFog) {
                    last->fogColor[0] = fogColor[0];
                    last->fogColor[1] = fogColor[1];
                    last->fogColor[2] = fogColor[2];
                    last->fogDistance = fogDistance;
                }

                /* Diagnostic: dump full parse state for shaders we know
                 * are falling back to white. Substring match tolerates
                 * stray trailing chars (\r, \t, spaces) that would break
                 * an exact Q_stricmp comparison. */
                if (s_worldMapAuditActive &&
                    (strstr(shaderName, "border11c") ||
                     strstr(shaderName, "xmetalfloor_wall_5b") ||
                     strstr(shaderName, "killblock_i4b"))) {
                    int ds;
                    ri.Printf(PRINT_ALL,
                        "[SHADER-DBG] registered '%s' stageCount=%d mapPath='%s' cull=%d portal=%d\n",
                        shaderName, stagesCount,
                        (last->mapPath[0] != '\0') ? last->mapPath : "(empty)",
                        cullMode, gotPortal ? 1 : 0);
                    for (ds = 0; ds < stagesCount; ++ds) {
                        ri.Printf(PRINT_ALL,
                            "[SHADER-DBG]   stage[%d] mapPath='%s' useLightmap=%d blend=%d alphaFunc=%d rgbGen=%d tcMods=%d\n",
                            ds,
                            (stages[ds].mapPath[0] != '\0') ? stages[ds].mapPath : "(empty)",
                            stages[ds].useLightmap, stages[ds].blendMode,
                            stages[ds].alphaFunc, stages[ds].rgbGen,
                            stages[ds].tcModCount);
                    }
                }
                if (gotSkyParms) {
                    Q_strncpyz(last->skyBoxBase, skyBoxBase, sizeof(last->skyBoxBase));
                }
                /* Do NOT default skyBoxBase for `surfaceparm sky` shaders
                 * that lack skyparms (cloud-layer skies, blacksky variants).
                 * GetSkyFaceTextureForSurface uses skyBoxBase to OVERRIDE
                 * the visible sky face — defaulting to env/space1 broke
                 * q3dm17 by drawing the asteroid cube over the authored
                 * blacksky stages. IBL still works via the r_pbr_ibl_skybox
                 * cvar default (env/space1) set at engine boot. The
                 * "sky-face lookup MISS" log is harmless — the caller
                 * correctly falls back to the shader's own parsed stages,
                 * which IS the right visible-sky render path here. */
                /* STEP 4: the previous code here cached stages[0].blendMode,
                 * alphaFunc, and a few tcMod params onto the shader-map
                 * entry as globals. All consumers now read stages[0].* via
                 * ShaderMap_GetBlendMode/AlphaFunc — no cache needed. */
            }
        }
    }
}

static void LoadAllShaders(void) {
    char **fileList;
    int numFiles;
    int i;

    if (s_shaderMapLoaded) return;
    s_shaderMapLoaded = qtrue;

    fileList = ri.FS_ListFiles("scripts", ".shader", &numFiles);
    if (fileList == NULL || numFiles == 0) {
        if (fileList) ri.FS_FreeFileList(fileList);
        ri.Printf(PRINT_WARNING, "Metal shader parser: no scripts/*.shader found\n");
        return;
    }

    /* ioq3 concatenates shader files in reverse FS_ListFiles order, then
     * uses the first matching shader text. Preserve that duplicate-name
     * precedence so q3dm4's textures/sfx/xdensegreyfog resolves to the
     * sfx.shader grey fog, not the earlier liquid.shader black variant. */
    for (i = numFiles - 1; i >= 0; --i) {
        char path[MAX_QPATH];
        char *buf;
        int len;
        int j;

        Com_sprintf(path, sizeof(path), "scripts/%s", fileList[i]);
        len = ri.FS_ReadFile(path, (void **)&buf);
        if (len <= 0 || buf == NULL) {
            if (buf) ri.FS_FreeFile(buf);
            continue;
        }
        /* Normalize CRLF → LF in place. The original id shader files ship
         * with Windows line endings (\r\n); COM_ParseExt leaves the \r
         * attached to the preceding token, so shader names parsed from
         * CRLF files are stored as 'textures/sfx/border11c\r' and fail
         * every subsequent lookup. Replacing \r with space also avoids
         * confusing the parser with an extra empty line. */
        for (j = 0; j < len; ++j) {
            if (buf[j] == '\r') buf[j] = ' ';
        }
        ParseShaderText(buf);
        ri.FS_FreeFile(buf);
    }

    ri.FS_FreeFileList(fileList);
    ri.Printf(PRINT_ALL, "Metal shader parser: %d shader->map entries loaded from %d files\n",
        s_shaderMapCount, numFiles);
}

/* `test_menu_assets` console command. Registers a curated list of
 * known menu / UI / HUD shaders so the structured `[asset-miss]`
 * diagnostic captures the menu-render path even when the boot cbuf
 * runs straight to demo (which skips main-menu rendering). The list
 * is harvested from prior wedged-run miss logs so each entry is one
 * known-failing or known-curious asset. Idempotent across calls.
 *
 * Diagnostic only — no rendering side effect (RegisterShader returns
 * a handle but the menu draw path doesn't run during `demo four`).
 * Remove after menu asset misses are classified and fixed. */
static void TestMenuAssets_f(void) {
    static const char *names[] = {
        /* Main-menu chrome / level previews */
        "menuback", "menubacknologo", "lagometer", "console", "disconnected",
        "levelShotDetail", "levelshots/q3dm1.tga",
        /* Medal awards */
        "medal_assist", "medal_capture", "medal_defend",
        "medal_excellent", "medal_gauntlet", "medal_impressive",
        /* Powerup overlays (gameplay HUD) */
        "powerups/battleSuit", "powerups/battleWeapon", "powerups/invisibility",
        "powerups/quad", "powerups/quadWeapon", "powerups/regen",
        /* Deferred-load icons (the `_df` suffix our strip fallback handles) */
        "icons/icona_machinegun_df", "icons/icona_plasma_df", "icons/icona_shotgun_df",
        "icons/iconh_red_df", "icons/iconh_yellow_df",
        "icons/iconr_red_df", "icons/iconr_shard_df",
        "icons/iconw_gauntlet_df", "icons/iconw_machinegun_df",
        "icons/iconw_plasma_df", "icons/iconw_rocket_df", "icons/iconw_shotgun_df",
        /* FX shaders that resolve via shader-map walk */
        "bloodMark", "bloodTrail", "bloodExplosion", "bulletExplosion",
        "markShadow", "wake", "viewBloodBlend", "waterBubble",
        "gfx/misc/tracer", "hasteSmokePuff", "shotgunSmokePuff",
        "smokePuff", "smokePuffRagePro",
        "plasmaExplosion", "rocketExplosion", "teleportEffect", "railDisc",
        "sprites/balloon3", "sprites/plasma1",
        /* explode animMap (single representative) */
        "explode11",
        /* 2D HUD primitives */
        "gfx/2d/backtile", "gfx/2d/bigchars", "gfx/2d/colorbar",
        "gfx/2d/select", "gfx/2d/defer.tga",
    };
    int i;
    int n = (int)(sizeof(names) / sizeof(names[0]));
    ri.Printf(PRINT_ALL, "[test_menu_assets] registering %d curated shaders\n", n);
    for (i = 0; i < n; ++i) {
        (void)RE_RegisterShader(names[i]);
    }
    ri.Printf(PRINT_ALL, "[test_menu_assets] done — grep '\\[asset-miss\\]' for misses\n");
}

static void RE_BeginRegistration(glconfig_t *config) {
    ri.Printf(PRINT_ALL, "RE_BeginRegistration: Metal stub\n");
    LoadAllShaders();
    EnsureWhiteTexture();
    EnsureSkyTexture();
    EnsureTimHellBaseTexture();
    EnsureTimHellAddTexture();
    /* Register the menu-asset audit command once. Cmd_AddCommand is
     * idempotent for repeated registrations — RE_BeginRegistration may
     * fire again on vid_restart; the engine drops the duplicate. */
    ri.Cmd_AddCommand("test_menu_assets", TestMenuAssets_f);
    /* Don't clobber vidWidth/vidHeight here — Swift's
     * Q3MetalRenderer_UpdateDrawableSize() is the authoritative source
     * (driven by MTKView's current drawable size, which the
     * troubleshooting patch locks to 960x444). Falling back to a sane
     * default ONLY when the drawable hasn't reported a size yet. */
    if (s_glConfig.vidWidth <= 0 || s_glConfig.vidHeight <= 0) {
        s_glConfig.vidWidth = 2796;
        s_glConfig.vidHeight = 1290;
    }
    s_glConfig.windowAspect = (float)s_glConfig.vidWidth / (float)s_glConfig.vidHeight;
    /* Keep the renderer viewport dimensions in sync with the engine.
     * Capture dimensions are set separately via
     * Q3MetalRenderer_UpdateCaptureSize() so upscaling paths can
     * render to a lower render target while AVI records the output
     * framebuffer at a different size. */
    if (ri.CL_SetScaling) {
        ri.CL_SetScaling(1.0f, s_glConfig.vidWidth, s_glConfig.vidHeight);
    }
    s_glConfig.colorBits = 32;
    s_glConfig.depthBits = 24;
    s_glConfig.stencilBits = 8;
    s_glConfig.isFullscreen = qtrue;
    s_glConfig.deviceSupportsGamma = qfalse;
    Q_strncpyz(s_glConfig.renderer_string, "Apple Metal (iOS)", sizeof(s_glConfig.renderer_string));
    Q_strncpyz(s_glConfig.vendor_string, "Apple", sizeof(s_glConfig.vendor_string));
    Q_strncpyz(s_glConfig.version_string, "Metal 4", sizeof(s_glConfig.version_string));
    s_frameSnapshot.drawableWidth = (uint32_t)s_glConfig.vidWidth;
    s_frameSnapshot.drawableHeight = (uint32_t)s_glConfig.vidHeight;
    s_frameSnapshot.clearColor[0] = 0.0f;
    s_frameSnapshot.clearColor[1] = 0.0f;
    s_frameSnapshot.clearColor[2] = 0.0f;
    s_frameSnapshot.clearColor[3] = 1.0f;
    *config = s_glConfig;
}

static qhandle_t s_nextStubSkinHandle = 1;

/* Q3 .skin file support. Each line maps a surface name to a texture:
 *   h_helmet,models/players/sarge/sarge.jpg
 *   u_torso,models/players/sarge/sarge.jpg
 *   tag_weapon,
 * An empty right-hand side means "hide this surface". */
#define METAL_SKIN_MAX_SURFACES 32
#define METAL_SKIN_MAX 256

typedef struct {
    char surface[MAX_QPATH];
    char shader[MAX_QPATH];
    qhandle_t textureHandle; /* 0 if surface should be hidden */
} metalSkinSurface_t;

typedef struct {
    qboolean inUse;
    char name[MAX_QPATH];
    int numSurfaces;
    metalSkinSurface_t surfaces[METAL_SKIN_MAX_SURFACES];
} metalSkin_t;

static metalSkin_t s_skins[METAL_SKIN_MAX];

static metalSkin_t *FindSkinByHandle(qhandle_t handle) {
    int idx;
    if (handle < 0x20000000) {
        return NULL;
    }
    idx = handle - 0x20000000;
    if (idx < 0 || idx >= METAL_SKIN_MAX) {
        return NULL;
    }
    if (!s_skins[idx].inUse) {
        return NULL;
    }
    return &s_skins[idx];
}

static qboolean ParseSkinText(const char *text, metalSkin_t *skin) {
    const char *p = text;
    skin->numSurfaces = 0;
    while (p && *p) {
        const char *lineStart = p;
        const char *lineEnd;
        const char *comma;
        char surfaceBuf[MAX_QPATH];
        char shaderBuf[MAX_QPATH];
        size_t surfaceLen;
        size_t shaderLen;

        while (*p && *p != '\n' && *p != '\r') {
            p++;
        }
        lineEnd = p;
        while (*p == '\n' || *p == '\r') {
            p++;
        }

        /* Trim trailing whitespace. */
        while (lineEnd > lineStart && (lineEnd[-1] == ' ' || lineEnd[-1] == '\t')) {
            lineEnd--;
        }
        /* Skip blank lines and comments. */
        {
            const char *skip = lineStart;
            while (skip < lineEnd && (*skip == ' ' || *skip == '\t')) {
                skip++;
            }
            if (skip >= lineEnd) {
                continue;
            }
            if (skip + 1 < lineEnd && skip[0] == '/' && skip[1] == '/') {
                continue;
            }
            lineStart = skip;
        }

        comma = memchr(lineStart, ',', (size_t)(lineEnd - lineStart));
        if (comma == NULL) {
            continue;
        }

        surfaceLen = (size_t)(comma - lineStart);
        if (surfaceLen >= sizeof(surfaceBuf)) {
            surfaceLen = sizeof(surfaceBuf) - 1;
        }
        memcpy(surfaceBuf, lineStart, surfaceLen);
        surfaceBuf[surfaceLen] = '\0';

        shaderLen = (size_t)(lineEnd - (comma + 1));
        if (shaderLen >= sizeof(shaderBuf)) {
            shaderLen = sizeof(shaderBuf) - 1;
        }
        memcpy(shaderBuf, comma + 1, shaderLen);
        shaderBuf[shaderLen] = '\0';

        /* tag_ entries are attachment points, not renderable surfaces. Skip. */
        if (strncmp(surfaceBuf, "tag_", 4) == 0) {
            continue;
        }

        if (skin->numSurfaces >= METAL_SKIN_MAX_SURFACES) {
            break;
        }
        Q_strncpyz(skin->surfaces[skin->numSurfaces].surface, surfaceBuf,
                   sizeof(skin->surfaces[skin->numSurfaces].surface));
        Q_strncpyz(skin->surfaces[skin->numSurfaces].shader, shaderBuf,
                   sizeof(skin->surfaces[skin->numSurfaces].shader));
        skin->surfaces[skin->numSurfaces].textureHandle = 0; /* lazy resolve */
        skin->numSurfaces += 1;
    }
    return (skin->numSurfaces > 0) ? qtrue : qfalse;
}

static qhandle_t LookupSkinSurfaceTexture(qhandle_t skinHandle, const char *surfaceName) {
    metalSkin_t *skin = FindSkinByHandle(skinHandle);
    int i;
    if (skin == NULL || surfaceName == NULL || surfaceName[0] == '\0') {
        return 0;
    }
    for (i = 0; i < skin->numSurfaces; ++i) {
        if (Q_stricmp(skin->surfaces[i].surface, surfaceName) == 0) {
            if (skin->surfaces[i].shader[0] == '\0') {
                /* Empty mapping: surface hidden. Return sentinel -1. */
                return (qhandle_t)-1;
            }
            if (skin->surfaces[i].textureHandle == 0) {
                skin->surfaces[i].textureHandle = RegisterTexture(skin->surfaces[i].shader);
            }
            return skin->surfaces[i].textureHandle;
        }
    }
    return 0;
}

static qhandle_t RE_RegisterModel(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return 0;
    }
    return ResolveAndRegisterModel(name);
}

static qhandle_t RE_RegisterSkin(const char *name) {
    int idx;
    char *text = NULL;
    int fileLen;

    if (name == NULL || name[0] == '\0') {
        return 0;
    }

    /* Reuse existing registration. */
    for (idx = 0; idx < METAL_SKIN_MAX; ++idx) {
        if (s_skins[idx].inUse && Q_stricmp(s_skins[idx].name, name) == 0) {
            return (qhandle_t)(0x20000000 + idx);
        }
    }

    /* Find a free slot. */
    for (idx = 0; idx < METAL_SKIN_MAX; ++idx) {
        if (!s_skins[idx].inUse) {
            break;
        }
    }
    if (idx >= METAL_SKIN_MAX) {
        ri.Printf(PRINT_WARNING, "Metal skin: registry full, dropping '%s'\n", name);
        return 0;
    }

    fileLen = ri.FS_ReadFile(name, (void **)&text);
    if (fileLen <= 0 || text == NULL) {
        ri.Printf(PRINT_DEVELOPER, "Metal skin: cannot read '%s'\n", name);
        if (text) {
            ri.FS_FreeFile(text);
        }
        /* Return a handle anyway so cgame doesn't treat this as failure;
         * just with zero surfaces the draw loop will fall back to MD3
         * shader lookup. */
        Com_Memset(&s_skins[idx], 0, sizeof(s_skins[idx]));
        Q_strncpyz(s_skins[idx].name, name, sizeof(s_skins[idx].name));
        s_skins[idx].inUse = qtrue;
        s_skins[idx].numSurfaces = 0;
        return (qhandle_t)(0x20000000 + idx);
    }

    Com_Memset(&s_skins[idx], 0, sizeof(s_skins[idx]));
    Q_strncpyz(s_skins[idx].name, name, sizeof(s_skins[idx].name));
    s_skins[idx].inUse = qtrue;
    ParseSkinText(text, &s_skins[idx]);
    ri.FS_FreeFile(text);

    ri.Printf(PRINT_DEVELOPER, "Metal skin: '%s' -> %d surface mappings\n",
              name, s_skins[idx].numSurfaces);

    if (s_nextStubSkinHandle <= idx) {
        s_nextStubSkinHandle = idx + 1;
    }
    return (qhandle_t)(0x20000000 + idx);
}
qhandle_t RE_RegisterShader(const char *name) { return RegisterTexture(name); }
qhandle_t RE_RegisterShaderNoMip(const char *name) { return RegisterTexture(name); }
/* Current world map name (e.g. "maps/q3dm6.bsp"). Swift uses the basename
 * to load the per-map RT light list (Resources/baseq3/pbr/lights/<map>.json,
 * baked offline from the RTX Remix <map>_lights.usda authoring files). */
static char s_worldMapName[MAX_QPATH];
const char *Q3MetalRenderer_GetWorldMapName(void) {
    return s_worldMapName;
}

static void RE_LoadWorldMap(const char *name) {
    if (name == NULL || name[0] == '\0') {
        s_worldMapName[0] = '\0';
        FreeWorldMapData();
        return;
    }

    Q_strncpyz(s_worldMapName, name, sizeof(s_worldMapName));
    if (!LoadWorldMapData(name)) {
        ri.Printf(PRINT_WARNING, "Metal world: falling back to empty world for '%s'\n", name);
    }
}
static void RE_SetWorldVisData(const byte *vis) {}
static void RE_EndRegistration(void) {}

static uint32_t s_clearSceneCalls;
static uint32_t s_renderSceneCalls;

static void RE_ClearScene(void) {
    s_clearSceneCalls += 1;
    s_sceneEntityCount = 0;
    /* Dlights are pushed AFTER ClearScene and consumed at RenderScene time.
     * Resetting here is safe: the world scene repopulates before its
     * RenderScene fires the snapshot write; the HUD scenes don't add
     * lights so an extra reset there is a no-op (snapshot.lightCount is
     * already locked in by the world scene's RenderScene and is only
     * rewritten when rdflags==0, guarding HUD scenes). */
    s_sceneLightCount = 0;
    /* Same reasoning as dlights: polys arrive between ClearScene and
     * RenderScene of the world pass. HUD scenes never AddPoly. */
    s_scenePolyCount = 0;
    s_scenePolyVertCount = 0;
    s_scenePortalSurfaceCount = 0;
    /* DO NOT reset s_entity{Vertex,Index,Draw}Count here. Cgame calls
     * ClearScene between every scene (world + HUD + HUD). If we wiped the
     * draw buffer here, the world scene's draws would be lost before the
     * HUD scenes' RE_RenderScene runs — which is exactly when Swift reads
     * s_frameSnapshot. Resets happen in RE_RenderScene (gated on world). */
    s_entityAcceptedThisFrame = 0;
    s_entityAcceptedThirdPersonThisFrame = 0;
    s_entityRejectedNullThisFrame = 0;
    s_entityRejectedTypeThisFrame = 0;
    s_entityRejectedModelThisFrame = 0;
}

static uint32_t s_rawEntryCount;  /* unconditional counter for debug */

static uint32_t MetalSceneEntityFlagsForRefEntity(const refEntity_t *re) {
    uint32_t flags = 0;
    if (re != NULL && (re->renderfx & RF_THIRD_PERSON)) {
        flags |= METAL_SCENE_ENTITY_FLAG_THIRD_PERSON;
    }
    return flags;
}

static uint32_t MetalEntityDrawFlagsForSceneEntity(const metalSceneEntity_t *sceneEntity,
                                                   uint32_t drawFlags) {
    if (sceneEntity != NULL &&
        (sceneEntity->flags & METAL_SCENE_ENTITY_FLAG_THIRD_PERSON)) {
        drawFlags |= METAL_ENTITY_DRAWFLAG_THIRD_PERSON;
    }
    if (sceneEntity != NULL && sceneEntity->entity.reType == RT_MODEL &&
        !(sceneEntity->entity.renderfx & (RF_NOSHADOW | RF_FIRST_PERSON | RF_DEPTHHACK))) {
        drawFlags |= Q3_METAL_ENTITY_DRAWFLAG_SHADOW_CASTER;
    }
    return drawFlags;
}

static void MetalAcceptSceneEntity(const refEntity_t *re, qboolean mirrored) {
    uint32_t flags = MetalSceneEntityFlagsForRefEntity(re);
    s_sceneEntities[s_sceneEntityCount].entity = *re;
    s_sceneEntities[s_sceneEntityCount].mirrored = mirrored;
    s_sceneEntities[s_sceneEntityCount].flags = flags;
    s_sceneEntityCount += 1;
    s_entityAcceptedThisFrame += 1;
    if (flags & METAL_SCENE_ENTITY_FLAG_THIRD_PERSON) {
        s_entityAcceptedThirdPersonThisFrame += 1;
    }
}

/* Optional historical first-person viewmodel fallback.  The modern native
 * cgame path is authoritative and this cvar defaults off.  Keeping the old
 * camera-relative model available lets us compare its placement/material
 * behavior against the native tag-driven path without removing modern
 * PBR/reflection routing. */
static qhandle_t s_syntheticViewmodelHandles[16];
static cvar_t *s_cvarSyntheticViewmodel;
static cvar_t *s_cvarSyntheticVmForward;
static cvar_t *s_cvarSyntheticVmRight;
static cvar_t *s_cvarSyntheticVmUp;
static cvar_t *s_cvarSyntheticVmScale;
static cvar_t *s_cvarSyntheticVmSway;
static cvar_t *s_cvarSyntheticDrawGun;

static qboolean MetalSyntheticViewmodelEnabled(void) {
    if (s_cvarSyntheticViewmodel == NULL) {
        s_cvarSyntheticViewmodel = ri.Cvar_Get("metal_synth_viewmodel", "0", CVAR_ARCHIVE);
    }
    return s_cvarSyntheticViewmodel->integer ? qtrue : qfalse;
}

static qhandle_t MetalSyntheticViewmodelHandle(int weapon) {
    static const char *names[] = {
        NULL,
        "models/weapons2/gauntlet/gauntlet.md3",
        "models/weapons2/machinegun/machinegun.md3",
        "models/weapons2/shotgun/shotgun.md3",
        "models/weapons2/grenadel/grenadel.md3",
        "models/weapons2/rocketl/rocketl.md3",
        "models/weapons2/lightning/lightning.md3",
        "models/weapons2/railgun/railgun.md3",
        "models/weapons2/plasma/plasma.md3",
        "models/weapons2/bfg/bfg.md3",
        "models/weapons2/grapple/grapple.md3"
    };
    if (weapon <= 0 || weapon >= (int)(sizeof(names) / sizeof(names[0])) ||
        names[weapon] == NULL) {
        return 0;
    }
    if (s_syntheticViewmodelHandles[weapon] == 0) {
        s_syntheticViewmodelHandles[weapon] = RE_RegisterModel(names[weapon]);
    }
    return s_syntheticViewmodelHandles[weapon];
}

static void MetalSynthesizeViewmodelEntity(const vec3_t vieworg,
                                           const vec3_t axis0,
                                           const vec3_t axis1,
                                           const vec3_t axis2) {
    refEntity_t entity;
    qhandle_t model;
    vec3_t origin;
    float t, swayRight, swayUp, swayAmp;
    float forward, right, up, scale;

    if (!MetalSyntheticViewmodelEnabled() || !s_world.loaded ||
        s_sceneEntityCount >= Q3_METAL_MAX_REFENTITIES) {
        return;
    }
    if (s_cvarSyntheticVmForward == NULL) {
        s_cvarSyntheticVmForward = ri.Cvar_Get("metal_vm_forward", "6", CVAR_ARCHIVE);
        s_cvarSyntheticVmRight = ri.Cvar_Get("metal_vm_right", "5", CVAR_ARCHIVE);
        /* Tuned for the current Hor+ vertical FOV.  The historical Vert-
         * branch used -4/0.3, but its narrower vertical FOV made that model
         * occupy a smaller/lower screen region. */
        s_cvarSyntheticVmUp = ri.Cvar_Get("metal_vm_up", "-5", CVAR_ARCHIVE);
        s_cvarSyntheticVmScale = ri.Cvar_Get("metal_vm_scale", "0.24", CVAR_ARCHIVE);
        s_cvarSyntheticVmSway = ri.Cvar_Get("metal_vm_sway", "0.4", CVAR_ARCHIVE);
        s_cvarSyntheticDrawGun = ri.Cvar_Get("cg_drawGun", "1", 0);
    }
    if (s_cvarSyntheticDrawGun != NULL && s_cvarSyntheticDrawGun->integer == 0) {
        return;
    }

    model = MetalSyntheticViewmodelHandle(cl.snap.ps.weapon);
    if (model == 0) {
        return;
    }

    forward = s_cvarSyntheticVmForward->value;
    right = s_cvarSyntheticVmRight->value;
    up = s_cvarSyntheticVmUp->value;
    scale = s_cvarSyntheticVmScale->value;
    swayAmp = s_cvarSyntheticVmSway->value;
    if (scale <= 0.0f) {
        scale = 0.24f;
    }

    Com_Memset(&entity, 0, sizeof(entity));
    entity.reType = RT_MODEL;
    entity.hModel = model;
    entity.renderfx = RF_DEPTHHACK | RF_FIRST_PERSON;
    entity.shader.rgba[0] = 255;
    entity.shader.rgba[1] = 255;
    entity.shader.rgba[2] = 255;
    entity.shader.rgba[3] = 255;

    VectorCopy(vieworg, origin);
    VectorMA(origin, forward, axis0, origin);
    VectorMA(origin, -right, axis1, origin);
    VectorMA(origin, up, axis2, origin);

    t = (float)cls.realtime * 0.002f;
    swayRight = sinf(t) * swayAmp;
    swayUp = cosf(t) * (swayAmp * 0.6f);
    VectorMA(origin, -swayRight, axis1, origin);
    VectorMA(origin, swayUp, axis2, origin);
    VectorCopy(origin, entity.origin);

    VectorScale(axis0, scale, entity.axis[0]);
    VectorScale(axis1, scale, entity.axis[1]);
    VectorScale(axis2, scale, entity.axis[2]);
    MetalAcceptSceneEntity(&entity, qfalse);
}

static void RE_AddRefEntityToScene(const refEntity_t *re, qboolean intShaderTime) {
    vec3_t cross;

    s_rawEntryCount += 1;  /* counted even for null/invalid */
    if (re == NULL || s_sceneEntityCount >= Q3_METAL_MAX_REFENTITIES) {
        s_entityRejectedNullThisFrame += 1;
        return;
    }
    /* oldorigin selects the destination camera; origin==oldorigin is a mirror.
     * Preserve roll/swing and all entities for visible-surface matching. */
    if (re->reType == RT_PORTALSURFACE) {
        if (s_scenePortalSurfaceCount < METAL_MAX_PORTAL_SURFACES)
            s_scenePortalSurfaces[s_scenePortalSurfaceCount++] = *re;
        s_entityAcceptedThisFrame += 1;
        return;
    }
    /* RT_SPRITE: billboard quad (plasma bolts, rail core, muzzle flashes,
     * smoke puffs). We accept sprites into the scene-entity list and emit
     * their geometry at RE_RenderScene time (camera-facing math requires
     * the view axes, which aren't known here). */
    if (re->reType == RT_SPRITE) {
        AuditOnce("ENTITY:RT_SPRITE");
        MetalAcceptSceneEntity(re, qfalse);
        return;
    }
    /* RT_LIGHTNING: beam from origin ("from") to oldorigin ("to"). We emit
     * a single view-aligned quad per bolt at RenderScene time (Q3's stock
     * path crosshatches 4 cores at 45°/90°/135° for volume; one core is
     * enough to confirm the path and visibly render a bolt on screen).
     * Follows the same defer-to-RenderScene pattern as RT_SPRITE because
     * the billboard math needs the viewer origin. */
    if (re->reType == RT_LIGHTNING) {
        AuditOnce("ENTITY:RT_LIGHTNING");
        MetalAcceptSceneEntity(re, qfalse);
        return;
    }
    /* RT_RAIL_CORE: the main rail gun beam — single view-aligned quad
     * between origin and oldorigin. Essentially the same as RT_LIGHTNING
     * but with r_railCoreWidth (Q3 default = 16). */
    if (re->reType == RT_RAIL_CORE) {
        AuditOnce("ENTITY:RT_RAIL_CORE");
        MetalAcceptSceneEntity(re, qfalse);
        return;
    }
    /* RT_RAIL_RINGS: the spiraling rings around the rail beam. Q3 emits
     * 4 rotated quads per segment; we emit one simplified quad per
     * segment with the ring texture (customShader) for MVP. */
    if (re->reType == RT_RAIL_RINGS) {
        AuditOnce("ENTITY:RT_RAIL_RINGS");
        MetalAcceptSceneEntity(re, qfalse);
        return;
    }
    /* RT_BEAM: grappling hook chain, CTF mission beams. Stock Q3 renders
     * it as a 6-segment solid-red cylinder; we emit a view-aligned red
     * quad between origin ("from") and oldorigin ("to") for MVP. */
    if (re->reType == RT_BEAM) {
        AuditOnce("ENTITY:RT_BEAM");
        MetalAcceptSceneEntity(re, qfalse);
        return;
    }
    if (re->reType != RT_MODEL) {
        AuditOnce("ENTITY:reType unknown");
        s_entityRejectedTypeThisFrame += 1;
        return;
    }
    if (re->hModel == 0 || FindModelByHandle(re->hModel) == NULL) {
        s_entityRejectedModelThisFrame += 1;
        return;
    }
    /* The optional synthetic path replaces the native first-person weapon
     * chain rather than drawing both.  Other RF_DEPTHHACK effects remain on
     * their normal route. */
    if (MetalSyntheticViewmodelEnabled() &&
        (re->renderfx & RF_FIRST_PERSON) != 0 &&
        (re->renderfx & RF_DEPTHHACK) != 0) {
        return;
    }

    /* Defensive origin/axis validation. Scoreboard/intermission scenes
     * (rdflags=0x1) intermittently submit refEntity_t instances with
     * astronomical origin values (Y ≈ 8e25, etc). If accepted, the
     * MD3 rasterizes triangles that span the entire viewport — with the
     * skin texture falling back to white, the whole frame blanks to
     * solid white. Reject non-finite or out-of-range coords up front.
     * 1e6 is well past any legitimate Q3 world coordinate (maps are
     * ~8192 units across) so the threshold has ample headroom. */
    {
        int c;
        qboolean badOrigin = qfalse;
        qboolean badAxis = qfalse;
        for (c = 0; c < 3 && !badOrigin; ++c) {
            float v = re->origin[c];
            if (!isfinite(v) || fabsf(v) > 1.0e6f) badOrigin = qtrue;
        }
        for (c = 0; c < 3 && !badAxis; ++c) {
            float v = re->axis[0][c];
            if (!isfinite(v)) badAxis = qtrue;
            v = re->axis[1][c]; if (!isfinite(v)) badAxis = qtrue;
            v = re->axis[2][c]; if (!isfinite(v)) badAxis = qtrue;
        }
        if (badOrigin || badAxis) {
            s_entityRejectedModelThisFrame += 1;
            AuditOnce(badOrigin ? "ENTITY:rejected-implausible-origin"
                                 : "ENTITY:rejected-non-finite-axis");
            return;
        }
    }

    CrossProduct(re->axis[0], re->axis[1], cross);
    MetalAcceptSceneEntity(re, (DotProduct(re->axis[2], cross) < 0.0f));
}
static void RE_AddPolyToScene(qhandle_t hShader, int numVerts, const polyVert_t *verts, int num) {
    int polyIdx;
    AuditOnce("POLY:RE_AddPolyToScene");
    if (hShader == 0 || verts == NULL || numVerts < 3) return;
    /* num is the number of polys in this batch, each with numVerts verts.
     * Blood/shadow/marks typically call with num=1. Iterate all regardless. */
    for (polyIdx = 0; polyIdx < num; ++polyIdx) {
        int vi;
        if (s_scenePolyCount >= Q3_METAL_MAX_SCENE_POLYS) return;
        if (s_scenePolyVertCount + numVerts > Q3_METAL_MAX_SCENE_POLY_VERTS) return;
        s_scenePolys[s_scenePolyCount].shader = hShader;
        s_scenePolys[s_scenePolyCount].firstVert = s_scenePolyVertCount;
        s_scenePolys[s_scenePolyCount].numVerts = numVerts;
        s_scenePolys[s_scenePolyCount].fogIndex =
            (uint32_t)MetalScenePolyFogIndex(&verts[polyIdx * numVerts], numVerts);
        for (vi = 0; vi < numVerts; ++vi) {
            s_scenePolyVerts[s_scenePolyVertCount + vi] = verts[polyIdx * numVerts + vi];
        }
        if (MetalRenderAuditEnabled()) {
            static int s_polyAuditCount = 0;
            if (s_polyAuditCount < 64) {
                int aMin = 255;
                int aMax = 0;
                float sMin = 9999.0f;
                float sMax = -9999.0f;
                float tMin = 9999.0f;
                float tMax = -9999.0f;
                for (vi = 0; vi < numVerts; ++vi) {
                    const polyVert_t *pv = &verts[polyIdx * numVerts + vi];
                    int a = pv->modulate.rgba[3];
                    if (a < aMin) aMin = a;
                    if (a > aMax) aMax = a;
                    if (pv->st[0] < sMin) sMin = pv->st[0];
                    if (pv->st[0] > sMax) sMax = pv->st[0];
                    if (pv->st[1] < tMin) tMin = pv->st[1];
                    if (pv->st[1] > tMax) tMax = pv->st[1];
                }
                ri.Printf(PRINT_DEVELOPER,
                    "[scene-poly-submit] shader=%d verts=%d alpha=%d..%d st=(%.2f..%.2f,%.2f..%.2f)\n",
                    (int)hShader, numVerts, aMin, aMax, sMin, sMax, tMin, tMax);
                s_polyAuditCount++;
            }
        }
        s_scenePolyVertCount += numVerts;
        s_scenePolyCount += 1;
    }
}
static int R_LightForPoint(vec3_t point, vec3_t ambientLight, vec3_t directedLight, vec3_t lightDir) { return 0; }

static void AppendSceneLight(const vec3_t org, float intensity, float r, float g, float b) {
    Q3MetalLight *L;
    if (s_sceneLightCount >= Q3_METAL_MAX_LIGHTS) return;
    L = &s_sceneLights[s_sceneLightCount++];
    L->origin[0] = org[0]; L->origin[1] = org[1]; L->origin[2] = org[2];
    L->radius = intensity;
    L->color[0] = r; L->color[1] = g; L->color[2] = b;
    L->_pad = 0.0f;
}

static void RE_AddLightToScene(const vec3_t org, float intensity, float r, float g, float b) {
    AppendSceneLight(org, intensity, r, g, b);
}

static void RE_AddAdditiveLightToScene(const vec3_t org, float intensity, float r, float g, float b) {
    /* Additive light in stock Q3 modulates the surface by a separate pass.
     * Our fragment adds contributions unconditionally, so additive vs
     * subtractive is already modeled by the color sign. Treat identically. */
    AppendSceneLight(org, intensity, r, g, b);
}

static void RE_AddLinearLightToScene(const vec3_t start, const vec3_t end, float intensity, float r, float g, float b) {
    /* Linear light (lightning beam) → 3 point lights spaced along the line.
     * Keeps the per-light struct uniform and is enough to light the beam's
     * glow along its length without a capsule distance calculation. */
    int i;
    for (i = 0; i < 3; ++i) {
        float t = (float)i * 0.5f;   /* 0.0, 0.5, 1.0 */
        vec3_t p;
        p[0] = start[0] + t * (end[0] - start[0]);
        p[1] = start[1] + t * (end[1] - start[1]);
        p[2] = start[2] + t * (end[2] - start[2]);
        AppendSceneLight(p, intensity, r, g, b);
    }
}

const Q3MetalLight *Q3MetalRenderer_GetLights(void) { return s_frameLights; }
const Q3MetalSceneSnapshot *Q3MetalRenderer_GetSceneSnapshots(void) { return s_sceneSnapshots; }

static void RE_RenderScene(const refdef_t *fd) {
    vec3_t vieworg;
    vec3_t axis0;
    vec3_t axis1;
    vec3_t axis2;
    float fovX;
    float fovY;

    if (fd == NULL) {
        return;
    }
    s_entitySceneTimeSeconds = (double)fd->time * 0.001;
    s_renderSceneCalls += 1;

    /* Per-frame world-surface animMap retarget. Walk only the draws we
     * tagged at map-load (fire/lava/teleport surfaces) and overwrite
     * stage-0 textureHandle with the current animation frame. Zero-cost
     * when animatedDrawCount == 0 (maps with no animated world shaders). */
    if (s_world.loaded && s_world.animatedDrawCount > 0 &&
        s_world.animShaderSlots != NULL && s_world.draws != NULL) {
        uint32_t i;
        qboolean animatedMaterialChanged = qfalse;
        float shaderTime = fd ? (float)fd->time * 0.001f : (float)cls.realtime * 0.001f;
        for (i = 0; i < s_world.drawCount; ++i) {
            int slot = s_world.animShaderSlots[i];
            if (slot >= 0) {
                int srcStageIndex = slot % Q3_MAX_STAGES;
                int drawStageIndex = (s_world.draws[i].stageCount == 1)
                                   ? 0 : srcStageIndex;
                qhandle_t h = ShaderMap_AnimatedSlotCurrentHandle(slot, shaderTime);
                if (h != 0 && drawStageIndex >= 0 &&
                    drawStageIndex < (int)s_world.draws[i].stageCount) {
                    if ((s_world.draws[i].flags & Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS) != 0 &&
                        s_world.draws[i].stages[drawStageIndex].textureHandle != (uint32_t)h) {
                        animatedMaterialChanged = qtrue;
                    }
                    s_world.draws[i].stages[drawStageIndex].textureHandle = (uint32_t)h;
                }
            }
        }
        if (animatedMaterialChanged) {
            __atomic_add_fetch(&s_animatedMaterialGeneration, 1u, __ATOMIC_RELEASE);
        }
    }

    VectorCopy(fd->vieworg, vieworg);
    VectorCopy(fd->viewaxis[0], axis0);
    VectorCopy(fd->viewaxis[1], axis1);
    VectorCopy(fd->viewaxis[2], axis2);
    fovX = fd->fov_x;
    fovY = fd->fov_y;

    /* Refdef fallback camera — gated behind cvar now that native cgame
     * writes a valid refdef. With cgame.qvm's broken ABI the refdef
     * arrived with invalid fov (< 45) and we'd synthesize one from
     * cl.snap.ps.origin. Unnecessary after commit 5977485.
     *   \metal_fallback_camera 1  (re-enable fallback)
     * If native cgame regresses, flip this on and watch the log for
     * 'Metal fallback camera[...]' to reconfirm the ABI issue. */
    {
        static cvar_t *s_cvarFallbackCam = NULL;
        if (s_cvarFallbackCam == NULL) {
            s_cvarFallbackCam = ri.Cvar_Get("metal_fallback_camera", "0", CVAR_ARCHIVE);
        }
        if (s_cvarFallbackCam->integer && s_world.loaded && fovX < 45.0f) {
            if (BuildFallbackSceneView(vieworg, axis0, axis1, axis2, &fovX, &fovY) && (s_sceneLogCounter % 60) == 0) {
                ri.Printf(
                    PRINT_WARNING,
                    "Metal fallback camera[%u]: repaired invalid refdef using cl.snap.ps origin=(%.2f %.2f %.2f) angles=(%.2f %.2f %.2f) fov=(%.2f %.2f)\n",
                    s_sceneLogCounter + 1,
                    cl.snap.ps.origin[0], cl.snap.ps.origin[1], cl.snap.ps.origin[2],
                    cl.viewangles[0], cl.viewangles[1], cl.viewangles[2],
                    fovX, fovY
                );
            }
        }
	    }

	    if (s_world.loaded && !(fd->rdflags & RDF_NOWORLDMODEL)) {
	        MetalWorldBuildVisibleDraws(vieworg, axis0, axis1, axis2, fovX, fovY, fd->areamask);
	    }

	    /* World-scene-only camera. HUD/portrait scenes would overwrite with
	     * their own view, projecting preserved world entity draws off-screen. */
	    if (fd->rdflags == 0) {
        s_frameSnapshot.shaderTime = Q3MetalRenderer_DiagnosticShaderTime((float)fd->time * 0.001f);
        s_framePortalSurfaceCount = s_scenePortalSurfaceCount;
        Com_Memcpy(s_framePortalSurfaces, s_scenePortalSurfaces,
                   s_framePortalSurfaceCount * sizeof(s_framePortalSurfaces[0]));
        s_sceneView.fovX = fovX;
        s_sceneView.fovY = fovY;
        s_sceneView.viewOrigin[0] = vieworg[0];
        s_sceneView.viewOrigin[1] = vieworg[1];
        s_sceneView.viewOrigin[2] = vieworg[2];
        s_sceneView.viewAxis[0] = axis0[0];
        s_sceneView.viewAxis[1] = axis0[1];
        s_sceneView.viewAxis[2] = axis0[2];
        s_sceneView.viewAxis[3] = axis1[0];
        s_sceneView.viewAxis[4] = axis1[1];
        s_sceneView.viewAxis[5] = axis1[2];
        s_sceneView.viewAxis[6] = axis2[0];
        s_sceneView.viewAxis[7] = axis2[1];
        s_sceneView.viewAxis[8] = axis2[2];

        MetalSynthesizeViewmodelEntity(vieworg, axis0, axis1, axis2);
    }

    s_sceneLogCounter += 1;
    if (MetalRenderAuditEnabled() && (s_sceneLogCounter % 60) == 0) {
	        ri.Printf(
	            PRINT_ALL,
	            "Metal debug refdef[%u]: vieworg=(%.2f %.2f %.2f) axis0=(%.3f %.3f %.3f) "
	            "axis1=(%.3f %.3f %.3f) axis2=(%.3f %.3f %.3f) fov=(%.2f %.2f) rdflags=0x%x worldLoaded=%d draws=%u visible=%u static=%u pvs=%d\n",
	            s_sceneLogCounter,
	            vieworg[0], vieworg[1], vieworg[2],
	            axis0[0], axis0[1], axis0[2],
            axis1[0], axis1[1], axis1[2],
            axis2[0], axis2[1], axis2[2],
	            fovX, fovY,
	            fd->rdflags,
	            s_world.loaded,
	            MetalWorldCurrentDrawCount(),
	            s_world.visibleDrawCount,
	            s_world.drawCount,
	            s_world.visibleDrawsValid ? 1 : 0
	        );
        ri.Printf(
            PRINT_ALL,
            "Metal entity queue[%u]: accepted=%u thirdPerson=%u rejectNull=%u rejectType=%u rejectModel=%u sceneEntities=%u clearCalls=%u renderCalls=%u rawEntries=%u\n",
            s_sceneLogCounter,
            s_entityAcceptedThisFrame,
            s_entityAcceptedThirdPersonThisFrame,
            s_entityRejectedNullThisFrame,
            s_entityRejectedTypeThisFrame,
            s_entityRejectedModelThisFrame,
            s_sceneEntityCount,
            s_clearSceneCalls,
            s_renderSceneCalls,
            s_rawEntryCount
        );
        s_clearSceneCalls = 0;
        s_renderSceneCalls = 0;
        s_rawEntryCount = 0;
        if (s_sceneEntityCount > 0) {
            uint32_t logIdx;
            uint32_t logged = 0;
            for (logIdx = 0; logIdx < s_sceneEntityCount && logged < 10; ++logIdx) {
                const metalSceneEntity_t *se = &s_sceneEntities[logIdx];
                const metalModel_t *mdl;
                const char *name;
                vec3_t firstVertWorld;
                qboolean haveFirstVert = qfalse;
                int depthHack;
                int thirdPerson;
                mdl = FindModelByHandle(se->entity.hModel);
                name = (mdl && mdl->inUse) ? mdl->name : "<unknown>";
                depthHack = (se->entity.renderfx & RF_DEPTHHACK) ? 1 : 0;
                thirdPerson = (se->flags & METAL_SCENE_ENTITY_FLAG_THIRD_PERSON) ? 1 : 0;

                /* Compute the first vertex's world position to verify the
                 * transform produces sensible coords. */
                if (mdl && mdl->md3) {
                    const md3Header_t *hdr = mdl->md3;
                    if (hdr->numSurfaces > 0) {
                        const md3Surface_t *surf = (const md3Surface_t *)((const byte *)hdr + hdr->ofsSurfaces);
                        if (surf->numVerts > 0) {
                            const md3XyzNormal_t *v = (const md3XyzNormal_t *)((const byte *)surf + surf->ofsXyzNormals);
                            float lx = v->xyz[0] * MD3_XYZ_SCALE;
                            float ly = v->xyz[1] * MD3_XYZ_SCALE;
                            float lz = v->xyz[2] * MD3_XYZ_SCALE;
                            firstVertWorld[0] = se->entity.origin[0]
                                + se->entity.axis[0][0]*lx + se->entity.axis[1][0]*ly + se->entity.axis[2][0]*lz;
                            firstVertWorld[1] = se->entity.origin[1]
                                + se->entity.axis[0][1]*lx + se->entity.axis[1][1]*ly + se->entity.axis[2][1]*lz;
                            firstVertWorld[2] = se->entity.origin[2]
                                + se->entity.axis[0][2]*lx + se->entity.axis[1][2]*ly + se->entity.axis[2][2]*lz;
                            haveFirstVert = qtrue;
                        }
                    }
                }

                if (haveFirstVert) {
                    ri.Printf(
                        PRINT_ALL,
                        "Metal cgame ent[%u/%u]: model='%s' origin=(%.1f %.1f %.1f) axis0=(%.2f %.2f %.2f) "
                        "rfx=0x%x hMdl=%d reType=%d cShader=%d cSkin=%d depthHack=%d thirdPerson=%d firstVtxWorld=(%.1f %.1f %.1f)\n",
                        s_sceneLogCounter, logIdx,
                        name,
                        se->entity.origin[0], se->entity.origin[1], se->entity.origin[2],
                        se->entity.axis[0][0], se->entity.axis[0][1], se->entity.axis[0][2],
                        se->entity.renderfx, se->entity.hModel, se->entity.reType,
                        se->entity.customShader, se->entity.customSkin,
                        depthHack, thirdPerson,
                        firstVertWorld[0], firstVertWorld[1], firstVertWorld[2]
                    );
                } else {
                    ri.Printf(
                        PRINT_ALL,
                        "Metal cgame ent[%u/%u]: model='%s' origin=(%.1f %.1f %.1f) axis0=(%.2f %.2f %.2f) "
                        "rfx=0x%x hMdl=%d reType=%d cShader=%d cSkin=%d depthHack=%d thirdPerson=%d firstVtxWorld=N/A\n",
                        s_sceneLogCounter, logIdx,
                        name,
                        se->entity.origin[0], se->entity.origin[1], se->entity.origin[2],
                        se->entity.axis[0][0], se->entity.axis[0][1], se->entity.axis[0][2],
                        se->entity.renderfx, se->entity.hModel, se->entity.reType,
                        se->entity.customShader, se->entity.customSkin,
                        depthHack, thirdPerson
                    );
                }
                logged += 1;
            }
        }
    }

	    if (s_world.loaded && !(fd->rdflags & RDF_NOWORLDMODEL)) {
	        s_frameSnapshot.worldVertexCount = s_world.vertexCount;
	        s_frameSnapshot.worldIndexCount = s_world.indexCount;
	        s_frameSnapshot.worldCommandCount = MetalWorldCurrentDrawCount();
	        s_frameSnapshot.worldGeneration = s_world.generation;
	    }

    /* Multi-scene: capture this scene's entity command range BEFORE
     * emission, then measure how many commands emission pushed. Pool
     * cursors (s_entityVertexCount etc.) grow monotonically across the
     * frame — RE_BeginFrame resets them. This replaces the previous
     * rdflags==0-gated reset which threw away HUD sub-scene geometry. */
    uint32_t sceneEntityCommandFirst = s_entityDrawCount;
    uint32_t sceneLightFirst = s_frameLightCount;

    if (s_sceneEntityCount > 0 || s_scenePolyCount > 0) {
        uint32_t totalEntityVerts = 0;
        uint32_t totalEntityIndices = 0;
        uint32_t totalEntityDraws = 0;
        uint32_t entityIndex;
        int polyIter;
        /* Poly budget: each poly contributes its own vert count + fan
         * triangulation (numVerts-2)*3 indices + 1 draw. */
        for (polyIter = 0; polyIter < s_scenePolyCount; ++polyIter) {
            int nv = s_scenePolys[polyIter].numVerts;
            if (nv < 3) continue;
            totalEntityVerts += (uint32_t)nv;
            totalEntityIndices += (uint32_t)((nv - 2) * 3);
            totalEntityDraws += 1;
        }

        for (entityIndex = 0; entityIndex < s_sceneEntityCount; ++entityIndex) {
            const metalSceneEntity_t *sceneEntity = &s_sceneEntities[entityIndex];
            const metalModel_t *model;
            const md3Header_t *header;
            const md3Surface_t *surface;
            int surfaceIndex;

            /* Sprite stages share one quad but require distinct material draws. */
            if (sceneEntity->entity.reType == RT_SPRITE) {
                totalEntityVerts += 4;
                totalEntityIndices += 6;
                totalEntityDraws += EntitySpriteStageDrawCount((qhandle_t)sceneEntity->entity.customShader);
                continue;
            }
            if (sceneEntity->entity.reType == RT_LIGHTNING) {
                totalEntityVerts += 4 * 4;
                totalEntityIndices += 4 * 6;
                totalEntityDraws += 1;
                continue;
            }
            if (sceneEntity->entity.reType == RT_RAIL_CORE) {
                totalEntityVerts += 4;
                totalEntityIndices += 6;
                totalEntityDraws += 1;
                continue;
            }
            if (sceneEntity->entity.reType == RT_RAIL_RINGS) {
                vec3_t railVec;
                float railLen;
                float segmentLength = MetalRailCvarValue("r_railSegmentLength", 32.0f);
                int numSegs;
                VectorSubtract(sceneEntity->entity.origin, sceneEntity->entity.oldorigin, railVec);
                railLen = VectorLength(railVec);
                numSegs = (int)(railLen / segmentLength);
                if (numSegs <= 0) numSegs = 1;
                if (numSegs > 1) numSegs--;
                totalEntityVerts += (uint32_t)(numSegs * 4);
                totalEntityIndices += (uint32_t)(numSegs * 6);
                totalEntityDraws += 1;
                continue;
            }
            if (sceneEntity->entity.reType == RT_BEAM) {
                totalEntityVerts += 6 * 4;
                totalEntityIndices += 6 * 6;
                totalEntityDraws += 1;
                continue;
            }

            model = FindModelByHandle(sceneEntity->entity.hModel);
            if (MetalInlineBrushModelValid(model)) {
                uint32_t bVerts = 0, bIndices = 0, bDraws = 0;
                MetalMeasureInlineBrushModel(model, &bVerts, &bIndices, &bDraws);
                totalEntityVerts += bVerts;
                totalEntityIndices += bIndices;
                totalEntityDraws += bDraws;
                continue;
            }
            if (model == NULL || model->md3 == NULL) {
                continue;
            }

            header = model->md3;
            surface = (const md3Surface_t *)((const byte *)header + header->ofsSurfaces);
            for (surfaceIndex = 0; surfaceIndex < header->numSurfaces; ++surfaceIndex) {
                const char *shaderName = NULL;
                int stageDraws = 0;
                if (sceneEntity->entity.customShader == 0 &&
                    sceneEntity->entity.customSkin == 0 &&
                    surface->numShaders > 0) {
                    const md3Shader_t *shader = (const md3Shader_t *)((const byte *)surface + surface->ofsShaders);
                    int shaderSlot = sceneEntity->entity.skinNum % surface->numShaders;
                    if (shaderSlot < 0) shaderSlot = 0;
                    shaderName = shader[shaderSlot].name;
                    stageDraws = EntityPickupStageDrawCount(shaderName);
                    if (EntityShaderHasAnimatedStages(shaderName)) {
                        stageDraws = EntitySpriteStageDrawCount(RegisterTexture(shaderName));
                    }
                }
                qhandle_t custom = (qhandle_t)sceneEntity->entity.customShader;
                const metalTexture_t *customTexture = FindTextureByHandle(custom);
                if (customTexture != NULL && EntityShaderHasAnimatedStages(customTexture->name)) {
                    stageDraws = EntitySpriteStageDrawCount(custom);
                }
                totalEntityVerts += (uint32_t)surface->numVerts;
                totalEntityIndices += (uint32_t)(surface->numTriangles * 3);
                totalEntityDraws += (uint32_t)(stageDraws > 0 ? stageDraws : 1);
                surface = (const md3Surface_t *)((const byte *)surface + surface->ofsEnd);
            }
        }

        if (totalEntityVerts > 0 && totalEntityIndices > 0 && totalEntityDraws > 0 &&
            EnsureEntitySceneCapacity(s_entityVertexCount + totalEntityVerts,
                                      s_entityIndexCount + totalEntityIndices,
                                      s_entityDrawCount + totalEntityDraws)) {
            /* Append to the per-frame pool instead of resetting. Pool
             * cursors are reset in RE_BeginFrame at frame start; each
             * RE_RenderScene pushes its scene's geometry onto the end. */
            uint32_t entityVertexCursor = s_entityVertexCount;
            uint32_t entityIndexCursor = s_entityIndexCount;
            uint32_t entityDrawCursor = s_entityDrawCount;
            {
                uint32_t drawInit;
                for (drawInit = entityDrawCursor;
                     drawInit < entityDrawCursor + totalEntityDraws;
                     ++drawInit) {
                    s_entityDraws[drawInit].fogIndex = Q3_METAL_NO_FOG;
                }
            }

            for (entityIndex = 0; entityIndex < s_sceneEntityCount; ++entityIndex) {
                const metalSceneEntity_t *sceneEntity = &s_sceneEntities[entityIndex];
                const metalModel_t *model;
                vec3_t effectiveOrigin;
                vec3_t effectiveAxis[3];
                const md3Header_t *header;
                const md3Surface_t *surface;
                int frameIndex;
                int oldFrameIndex;
                float backlerp;
                float frontlerp;
                vec4_t entityColor;
                uint32_t entityFogIndex;
                int surfaceIndex;

                /* RT_SPRITE: billboard quad facing the camera. Q3 view
                 * axis convention: axis[0]=forward, axis[1]=left,
                 * axis[2]=up — so right_world = -axis1, up_world = axis2.
                 * Uses additive blend (flags bit) + the additive entity
                 * pipeline which already runs depth-read-only (no write)
                 * via additiveEntityDepthStencilState. Covers plasma
                 * bolts, rail core, muzzle flashes, smoke puffs. */
                if (sceneEntity->entity.reType == RT_SPRITE) {
                    uint32_t baseVertex = entityVertexCursor;
                    uint32_t firstIndex = entityIndexCursor;
                    float radius = sceneEntity->entity.radius;
                    vec3_t right, up;
                    vec3_t v0, v1, v2, v3;
                    float r, g, b, a;
                    int i;
                    if (sceneEntity->entity.rotation == 0.0f) {
                        VectorScale(axis1, -radius, right);
                        VectorScale(axis2,  radius, up);
                    } else {
                        float ang = (float)(M_PI / 180.0) * sceneEntity->entity.rotation;
                        float s = sinf(ang);
                        float c = cosf(ang);
                        vec3_t left;

                        VectorScale(axis1, c * radius, left);
                        VectorMA(left, -s * radius, axis2, left);

                        VectorScale(axis2, c * radius, up);
                        VectorMA(up, s * radius, axis1, up);

                        VectorSubtract(vec3_origin, left, right);
                    }
                    /* Four billboard corners. CCW order with UV
                     * origin at top-left (Q3 tex convention). */
                    VectorSubtract(sceneEntity->entity.origin, right, v0);
                    VectorSubtract(v0, up, v0);
                    VectorAdd(sceneEntity->entity.origin, right, v1);
                    VectorSubtract(v1, up, v1);
                    VectorAdd(sceneEntity->entity.origin, right, v2);
                    VectorAdd(v2, up, v2);
                    VectorSubtract(sceneEntity->entity.origin, right, v3);
                    VectorAdd(v3, up, v3);
                    r = (float)sceneEntity->entity.shader.rgba[0] / 255.0f;
                    g = (float)sceneEntity->entity.shader.rgba[1] / 255.0f;
                    b = (float)sceneEntity->entity.shader.rgba[2] / 255.0f;
                    a = (float)sceneEntity->entity.shader.rgba[3] / 255.0f;
                    /* Emit 4 verts: BL, BR, TR, TL */
                    s_entityVertices[baseVertex + 0].position[0] = v0[0];
                    s_entityVertices[baseVertex + 0].position[1] = v0[1];
                    s_entityVertices[baseVertex + 0].position[2] = v0[2];
                    s_entityVertices[baseVertex + 0].texCoord[0] = 0.0f;
                    s_entityVertices[baseVertex + 0].texCoord[1] = 1.0f;
                    s_entityVertices[baseVertex + 1].position[0] = v1[0];
                    s_entityVertices[baseVertex + 1].position[1] = v1[1];
                    s_entityVertices[baseVertex + 1].position[2] = v1[2];
                    s_entityVertices[baseVertex + 1].texCoord[0] = 1.0f;
                    s_entityVertices[baseVertex + 1].texCoord[1] = 1.0f;
                    s_entityVertices[baseVertex + 2].position[0] = v2[0];
                    s_entityVertices[baseVertex + 2].position[1] = v2[1];
                    s_entityVertices[baseVertex + 2].position[2] = v2[2];
                    s_entityVertices[baseVertex + 2].texCoord[0] = 1.0f;
                    s_entityVertices[baseVertex + 2].texCoord[1] = 0.0f;
                    s_entityVertices[baseVertex + 3].position[0] = v3[0];
                    s_entityVertices[baseVertex + 3].position[1] = v3[1];
                    s_entityVertices[baseVertex + 3].position[2] = v3[2];
                    s_entityVertices[baseVertex + 3].texCoord[0] = 0.0f;
                    s_entityVertices[baseVertex + 3].texCoord[1] = 0.0f;
                    for (i = 0; i < 4; ++i) {
                        s_entityVertices[baseVertex + i].lightmapTexCoord[0] = 0.0f;
                        s_entityVertices[baseVertex + i].lightmapTexCoord[1] = 0.0f;
                        s_entityVertices[baseVertex + i].color[0] = r;
                        s_entityVertices[baseVertex + i].color[1] = g;
                        s_entityVertices[baseVertex + i].color[2] = b;
                        s_entityVertices[baseVertex + i].color[3] = a;
                        /* Billboard normals must not inherit reused model-vertex memory. */
                        VectorScale(axis0, -1.0f, s_entityVertices[baseVertex + i].normal);
                    }
                    /* Two triangles: 0-1-2, 0-2-3. */
                    s_entityIndices[entityIndexCursor + 0] = baseVertex + 0;
                    s_entityIndices[entityIndexCursor + 1] = baseVertex + 1;
                    s_entityIndices[entityIndexCursor + 2] = baseVertex + 2;
                    s_entityIndices[entityIndexCursor + 3] = baseVertex + 0;
                    s_entityIndices[entityIndexCursor + 4] = baseVertex + 2;
                    s_entityIndices[entityIndexCursor + 5] = baseVertex + 3;
                    entityVertexCursor += 4;
                    entityIndexCursor += 6;

                    /* Preserve every authored sprite stage and select animMap
                     * by this entity's own shader clock. Stage aliases are immutable:
                     * simultaneous explosions of different ages cannot retarget each other. */
                    {
                        qhandle_t shaderHandle = (qhandle_t)sceneEntity->entity.customShader;
                        const metalTexture_t *shaderTexture = FindTextureByHandle(shaderHandle);
                        const metalShaderMap_t *entry = shaderTexture != NULL
                            ? EntityShaderLookupEntryCached(shaderTexture->name) : NULL;
                        float shaderTime = fmaxf((float)(s_entitySceneTimeSeconds - sceneEntity->entity.shaderTime.f), 0.0f);
                        int emitted = 0;
                        for (int si = 0; entry != NULL && si < entry->stageCount; ++si) {
                            qhandle_t stageHandle = RegisterSpriteStageTexture(shaderHandle, si, shaderTime);
                            if (stageHandle == 0) continue;
                            s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                            s_entityDraws[entityDrawCursor].indexCount = 6;
                            s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)stageHandle;
                            s_entityDraws[entityDrawCursor].flags = EntityFlagsForTexture(
                                stageHandle, Q3_METAL_ENTITY_DRAWFLAG_NOCULL, qfalse);
                            SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity, stageHandle);
                            entityDrawCursor++;
                            emitted++;
                        }
                        if (emitted == 0) {
                            s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                            s_entityDraws[entityDrawCursor].indexCount = 6;
                            s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)shaderHandle;
                            s_entityDraws[entityDrawCursor].flags = EntityFlagsForTexture(
                                shaderHandle, Q3_METAL_ENTITY_DRAWFLAG_NOCULL, qtrue);
                            SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity, shaderHandle);
                            entityDrawCursor++;
                        }
                    }
                    continue;
                }

                if (sceneEntity->entity.reType == RT_LIGHTNING) {
                    uint32_t firstIndex = entityIndexCursor;
                    const float *start = sceneEntity->entity.origin;
                    const float *end = sceneEntity->entity.oldorigin;
                    vec3_t beamDir, v1, v2, right;
                    float len;
                    float sideLen;
                    float r, g, b, a;
                    int i;

                    VectorSubtract(end, start, beamDir);
                    len = VectorNormalize(beamDir);
                    if (len == 0.0f) continue;

                    VectorSubtract(start, vieworg, v1);
                    if (VectorNormalize(v1) < 0.001f) {
                        VectorCopy(axis0, v1);
                    }
                    VectorSubtract(end, vieworg, v2);
                    if (VectorNormalize(v2) < 0.001f) {
                        VectorCopy(axis0, v2);
                    }
                    CrossProduct(v1, v2, right);
                    sideLen = VectorNormalize(right);
                    if (sideLen < 0.001f) {
                        CrossProduct(beamDir, axis2, right);
                        sideLen = VectorNormalize(right);
                    }
                    if (sideLen < 0.001f) {
                        CrossProduct(beamDir, axis1, right);
                        sideLen = VectorNormalize(right);
                    }
                    if (sideLen < 0.001f) {
                        PerpendicularVector(right, beamDir);
                    }

                    r = (float)sceneEntity->entity.shader.rgba[0] / 255.0f;
                    g = (float)sceneEntity->entity.shader.rgba[1] / 255.0f;
                    b = (float)sceneEntity->entity.shader.rgba[2] / 255.0f;
                    a = (float)sceneEntity->entity.shader.rgba[3] / 255.0f;
                    /* CG_LightningBolt zero-inits refEntity_t and does not
                     * author shaderRGBA. Keep the beam visible even before
                     * shader rgbGen wave modulation is applied. */
                    if (r <= 0.0f && g <= 0.0f && b <= 0.0f) {
                        r = 1.0f;
                        g = 1.0f;
                        b = 1.0f;
                    }
                    if (a <= 0.0f) {
                        a = 1.0f;
                    }

                    for (i = 0; i < 4; ++i) {
                        vec3_t temp;
                        MetalEmitRailCore(&entityVertexCursor, &entityIndexCursor,
                                          start, end, right, len, 18.0f,
                                          r, g, b, a);
                        RotatePointAroundVector(temp, beamDir, right, 45.0f);
                        VectorCopy(temp, right);
                    }

                    s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                    s_entityDraws[entityDrawCursor].indexCount = entityIndexCursor - firstIndex;
                    s_entityDraws[entityDrawCursor].textureHandle =
                        (uint32_t)sceneEntity->entity.customShader;
                    s_entityDraws[entityDrawCursor].flags =
                        EntityFlagsForTexture((qhandle_t)sceneEntity->entity.customShader,
                                              Q3_METAL_ENTITY_DRAWFLAG_NOCULL,
                                              qfalse);
                    /* lightningBoltNew is authored GL_ONE/GL_ONE. Force the
                     * beam through the additive-full visible path even if a
                     * texture/material metadata miss leaves blendMode at 0. */
                    s_entityDraws[entityDrawCursor].flags &=
                        ~(Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE |
                          Q3_METAL_ENTITY_DRAWFLAG_ALPHA |
                          Q3_METAL_ENTITY_DRAWFLAG_FILTER |
                          Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT |
                          Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP);
                    s_entityDraws[entityDrawCursor].flags |=
                        Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL |
                        Q3_METAL_ENTITY_DRAWFLAG_ATEST_GT0;
                    EmitMetalEntityStageAuditForHandle(
                        (qhandle_t)sceneEntity->entity.customShader,
                        "lightning");
                    SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity,
                                       (qhandle_t)sceneEntity->entity.customShader);
                    entityDrawCursor += 1;
                    continue;
                }

                if (sceneEntity->entity.reType == RT_RAIL_CORE) {
                    uint32_t firstIndex = entityIndexCursor;
                    const float *start = sceneEntity->entity.origin;
                    const float *end = sceneEntity->entity.oldorigin;
                    vec3_t beamDir, v1, v2, right;
                    float len;
                    float r, g, b, a;
                    float spanWidth = (float)MetalRailCvarInteger("r_railCoreWidth", 6);

                    VectorSubtract(end, start, beamDir);
                    len = VectorNormalize(beamDir);
                    if (len == 0.0f) continue;

                    VectorSubtract(start, vieworg, v1); VectorNormalize(v1);
                    VectorSubtract(end, vieworg, v2);   VectorNormalize(v2);
                    CrossProduct(v1, v2, right);
                    VectorNormalize(right);

                    r = (float)sceneEntity->entity.shader.rgba[0] / 255.0f;
                    g = (float)sceneEntity->entity.shader.rgba[1] / 255.0f;
                    b = (float)sceneEntity->entity.shader.rgba[2] / 255.0f;
                    a = (float)sceneEntity->entity.shader.rgba[3] / 255.0f;

                    MetalEmitRailCore(&entityVertexCursor, &entityIndexCursor,
                                      start, end, right, len, spanWidth,
                                      r, g, b, a);

                    s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                    s_entityDraws[entityDrawCursor].indexCount = 6;
                    s_entityDraws[entityDrawCursor].textureHandle =
                        (uint32_t)sceneEntity->entity.customShader;
                    s_entityDraws[entityDrawCursor].flags =
                        EntityFlagsForTexture((qhandle_t)sceneEntity->entity.customShader,
                                              Q3_METAL_ENTITY_DRAWFLAG_NOCULL,
                                              qfalse);
                    EmitMetalEntityStageAuditForHandle(
                        (qhandle_t)sceneEntity->entity.customShader,
                        "rail_core");
                    SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity,
                                       (qhandle_t)sceneEntity->entity.customShader);
                    entityDrawCursor += 1;
                    continue;
                }

                if (sceneEntity->entity.reType == RT_BEAM) {
                    uint32_t firstIndex = entityIndexCursor;
                    const float *start = sceneEntity->entity.origin;
                    const float *end = sceneEntity->entity.oldorigin;
                    vec3_t direction, normalizedDirection, perpvec;
                    float len;
                    qhandle_t texHandle;
                    int i;

                    VectorSubtract(end, start, direction);
                    VectorCopy(direction, normalizedDirection);
                    len = VectorNormalize(normalizedDirection);
                    if (len == 0.0f) continue;

                    PerpendicularVector(perpvec, normalizedDirection);
                    VectorScale(perpvec, 4.0f, perpvec);

                    for (i = 0; i < 6; ++i) {
                        uint32_t vbase = entityVertexCursor;
                        vec3_t s0, s1, e0, e1, rot0, rot1;
                        RotatePointAroundVector(rot0, normalizedDirection, perpvec, (360.0f / 6.0f) * i);
                        RotatePointAroundVector(rot1, normalizedDirection, perpvec, (360.0f / 6.0f) * (i + 1));
                        VectorAdd(start, rot0, s0);
                        VectorAdd(start, rot1, s1);
                        VectorAdd(end, rot1, e1);
                        VectorAdd(end, rot0, e0);

                        MetalSetEntityVertex(vbase + 0, s0, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f);
                        MetalSetEntityVertex(vbase + 1, s1, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 1.0f);
                        MetalSetEntityVertex(vbase + 2, e1, 1.0f, 1.0f, 1.0f, 0.0f, 0.0f, 1.0f);
                        MetalSetEntityVertex(vbase + 3, e0, 1.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f);

                        s_entityIndices[entityIndexCursor + 0] = vbase + 0;
                        s_entityIndices[entityIndexCursor + 1] = vbase + 1;
                        s_entityIndices[entityIndexCursor + 2] = vbase + 2;
                        s_entityIndices[entityIndexCursor + 3] = vbase + 0;
                        s_entityIndices[entityIndexCursor + 4] = vbase + 2;
                        s_entityIndices[entityIndexCursor + 5] = vbase + 3;
                        entityVertexCursor += 4;
                        entityIndexCursor += 6;
                    }

                    texHandle = (qhandle_t)EnsureWhiteTexture();
                    s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                    s_entityDraws[entityDrawCursor].indexCount = entityIndexCursor - firstIndex;
                    s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)texHandle;
                    s_entityDraws[entityDrawCursor].flags =
                        Q3_METAL_ENTITY_DRAWFLAG_NOCULL |
                        Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL;
                    EmitMetalEntityStageAuditForHandle(texHandle, "beam");
                    SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity,
                                       (qhandle_t)texHandle);
                    entityDrawCursor += 1;
                    continue;
                }

                if (sceneEntity->entity.reType == RT_RAIL_RINGS) {
                    uint32_t firstIndex = entityIndexCursor;
                    const float *a0 = sceneEntity->entity.oldorigin; /* start */
                    const float *a1 = sceneEntity->entity.origin;    /* end */
                    vec3_t vec, right, up;
                    vec3_t pos[4];
                    float len;
                    float segmentLength = MetalRailCvarValue("r_railSegmentLength", 32.0f);
                    int spanWidth = MetalRailCvarInteger("r_railWidth", 16);
                    int numSegs;
                    int seg;
                    float r, g, b, a;
                    uint32_t localIndexCount = 0;
                    int j;

                    VectorSubtract(a1, a0, vec);
                    len = VectorNormalize(vec);
                    if (len == 0.0f) continue;
                    MakeNormalVectors(vec, right, up);

                    numSegs = (int)(len / segmentLength);
                    if (numSegs <= 0) numSegs = 1;
                    VectorScale(vec, segmentLength, vec);
                    if (numSegs > 1) numSegs--;
                    if (!numSegs) continue;

                    r = (float)sceneEntity->entity.shader.rgba[0] / 255.0f;
                    g = (float)sceneEntity->entity.shader.rgba[1] / 255.0f;
                    b = (float)sceneEntity->entity.shader.rgba[2] / 255.0f;
                    a = (float)sceneEntity->entity.shader.rgba[3] / 255.0f;

                    for (j = 0; j < 4; ++j) {
                        vec3_t v;
                        float c = cosf((float)(M_PI / 180.0) * (45.0f + (float)j * 90.0f));
                        float s = sinf((float)(M_PI / 180.0) * (45.0f + (float)j * 90.0f));
                        v[0] = (right[0] * c + up[0] * s) * 0.25f * (float)spanWidth;
                        v[1] = (right[1] * c + up[1] * s) * 0.25f * (float)spanWidth;
                        v[2] = (right[2] * c + up[2] * s) * 0.25f * (float)spanWidth;
                        VectorAdd(a0, v, pos[j]);
                        if (numSegs > 1) {
                            VectorAdd(pos[j], vec, pos[j]);
                        }
                    }

                    for (seg = 0; seg < numSegs; ++seg) {
                        uint32_t segBase = entityVertexCursor;
                        int vi;

                        for (vi = 0; vi < 4; ++vi) {
                            MetalSetEntityVertex(segBase + vi, pos[vi],
                                                 (float)(vi < 2),
                                                 (float)(vi && vi != 3),
                                                 r, g, b, a);
                            VectorAdd(pos[vi], vec, pos[vi]);
                        }
                        s_entityIndices[entityIndexCursor + 0] = segBase + 0;
                        s_entityIndices[entityIndexCursor + 1] = segBase + 1;
                        s_entityIndices[entityIndexCursor + 2] = segBase + 3;
                        s_entityIndices[entityIndexCursor + 3] = segBase + 3;
                        s_entityIndices[entityIndexCursor + 4] = segBase + 1;
                        s_entityIndices[entityIndexCursor + 5] = segBase + 2;
                        entityVertexCursor += 4;
                        entityIndexCursor += 6;
                        localIndexCount += 6;
                    }

                    s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                    s_entityDraws[entityDrawCursor].indexCount = localIndexCount;
                    s_entityDraws[entityDrawCursor].textureHandle =
                        (uint32_t)sceneEntity->entity.customShader;
                    s_entityDraws[entityDrawCursor].flags =
                        EntityFlagsForTexture((qhandle_t)sceneEntity->entity.customShader,
                                              Q3_METAL_ENTITY_DRAWFLAG_NOCULL,
                                              qfalse);
                    EmitMetalEntityStageAuditForHandle(
                        (qhandle_t)sceneEntity->entity.customShader,
                        "rail_rings");
                    SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity,
                                       (qhandle_t)sceneEntity->entity.customShader);
                    entityDrawCursor += 1;
                    continue;
                }

                model = FindModelByHandle(sceneEntity->entity.hModel);
                if (MetalInlineBrushModelValid(model)) {
                    MetalEmitInlineBrushModel(sceneEntity, model,
                                              &entityVertexCursor,
                                              &entityIndexCursor,
                                              &entityDrawCursor);
                    continue;
                }
                if (model == NULL || model->md3 == NULL) {
                    continue;
                }

                header = model->md3;
                frameIndex = sceneEntity->entity.frame;
                oldFrameIndex = sceneEntity->entity.oldframe;
                if (header->numFrames <= 0) {
                    continue;
                }
                if (frameIndex < 0 || frameIndex >= header->numFrames) {
                    frameIndex = 0;
                }
                if (oldFrameIndex < 0 || oldFrameIndex >= header->numFrames) {
                    oldFrameIndex = frameIndex;
                }
                entityFogIndex = MetalMD3FogIndex(
                    header, &sceneEntity->entity, frameIndex,
                    (fd->rdflags & RDF_NOWORLDMODEL) == 0);

                backlerp = sceneEntity->entity.backlerp;
                if (backlerp < 0.0f) {
                    backlerp = 0.0f;
                } else if (backlerp > 1.0f) {
                    backlerp = 1.0f;
                }
                frontlerp = 1.0f - backlerp;

                if (sceneEntity->entity.shader.rgba[3] == 0) {
                    entityColor[0] = 1.0f;
                    entityColor[1] = 1.0f;
                    entityColor[2] = 1.0f;
                    entityColor[3] = 1.0f;
                } else {
                    entityColor[0] = (float)sceneEntity->entity.shader.rgba[0] / 255.0f;
                    entityColor[1] = (float)sceneEntity->entity.shader.rgba[1] / 255.0f;
                    entityColor[2] = (float)sceneEntity->entity.shader.rgba[2] / 255.0f;
                    entityColor[3] = (float)sceneEntity->entity.shader.rgba[3] / 255.0f;
                }

                /* Sample BSP lightgrid at the entity's lighting origin.
                 * Ambient + directed are 0..1; lightDir is a unit vec.
                 * Applied per-vertex in the inner loop as Lambert diffuse. */
                vec3_t entityAmbient, entityDirected, entityLightDir;
                SetupEntityLighting(&sceneEntity->entity, entityAmbient, entityDirected, entityLightDir);

                /* Use the entity transform as submitted by cgame. */
                VectorCopy(sceneEntity->entity.origin, effectiveOrigin);
                VectorCopy(sceneEntity->entity.axis[0], effectiveAxis[0]);
                VectorCopy(sceneEntity->entity.axis[1], effectiveAxis[1]);
                VectorCopy(sceneEntity->entity.axis[2], effectiveAxis[2]);

                surface = (const md3Surface_t *)((const byte *)header + header->ofsSurfaces);
                for (surfaceIndex = 0; surfaceIndex < header->numSurfaces; ++surfaceIndex) {
                    const md3Triangle_t *triangles = (const md3Triangle_t *)((const byte *)surface + surface->ofsTriangles);
                    const md3St_t *st = (const md3St_t *)((const byte *)surface + surface->ofsSt);
                    const md3XyzNormal_t *currentFrameVerts = (const md3XyzNormal_t *)((const byte *)surface + surface->ofsXyzNormals) + frameIndex * surface->numVerts;
                    const md3XyzNormal_t *oldFrameVerts = (const md3XyzNormal_t *)((const byte *)surface + surface->ofsXyzNormals) + oldFrameIndex * surface->numVerts;
                    qhandle_t textureHandle = EnsureWhiteTexture();
                    const char *shaderNameForStages = NULL;
                    uint32_t drawFlags = Q3_METAL_ENTITY_DRAWFLAG_NOCULL;
                    uint32_t baseDrawFlags;
                    uint32_t baseVertex = entityVertexCursor;
                    uint32_t firstIndex = entityIndexCursor;
                    int vertexIndex;
                    int triangleIndex;

                    if (sceneEntity->entity.customShader != 0) {
                        textureHandle = sceneEntity->entity.customShader;
                    } else if (sceneEntity->entity.customSkin != 0) {
                        qhandle_t skinTex = LookupSkinSurfaceTexture(
                            sceneEntity->entity.customSkin, surface->name);
                        if (skinTex == (qhandle_t)-1) {
                            /* Skin explicitly hides this surface. */
                            surface = (const md3Surface_t *)((const byte *)surface + surface->ofsEnd);
                            continue;
                        }
                        if (skinTex != 0) {
                            textureHandle = skinTex;
                        } else if (surface->numShaders > 0) {
                            const md3Shader_t *shader = (const md3Shader_t *)((const byte *)surface + surface->ofsShaders);
                            textureHandle = RegisterTexture(shader[0].name);
                        }
                    } else if (surface->numShaders > 0) {
                        const md3Shader_t *shader = (const md3Shader_t *)((const byte *)surface + surface->ofsShaders);
                        int shaderSlot = sceneEntity->entity.skinNum % surface->numShaders;
                        if (shaderSlot < 0) {
                            shaderSlot = 0;
                        }
                        shaderNameForStages = shader[shaderSlot].name;
                        textureHandle = RegisterTexture(shader[shaderSlot].name);
                    }

                    if (sceneEntity->entity.renderfx & RF_DEPTHHACK) {
                        drawFlags |= Q3_METAL_ENTITY_DRAWFLAG_DEPTHHACK;
                    }
                    baseDrawFlags = drawFlags;
                    qboolean surfaceExplicitIdentityFullbright =
                        EntityTextureWantsExplicitIdentityFullbright(textureHandle, shaderNameForStages);
                    {
                        drawFlags = EntityFlagsForTexture(textureHandle, drawFlags, qtrue);
                        if (surfaceExplicitIdentityFullbright) {
                            EmitEntityFullbrightAudit(shaderNameForStages, textureHandle);
                        }
                        /* === [QUAD-EMIT] runtime trace for chrome-shell draws ===
                         * When the entity uses a customShader whose texture name
                         * contains "quad" (powerups/quadWeapon for the viewmodel
                         * chrome shell), log everything the entity draw cmd will
                         * carry so we can diff what cgame emitted vs what reached
                         * the Swift entity loop. Logged to the same Documents/
                         * baseq3/metalshader.log file as [METAL-SHADER] dumps so
                         * one devicectl pull captures both. */
                        if (sceneEntity->entity.customShader != 0) {
                            const metalTexture_t *tex = FindTextureByHandle(textureHandle);
                            const char *texName = (tex != NULL) ? tex->name : "(no-tex)";
                            if (Q_stristr(texName, "quad") || Q_stristr(texName, "powerup") ||
                                Q_stristr(texName, "battle") || Q_stristr(texName, "regen")) {
                                static FILE *s_quadEmitFP = NULL;
                                if (s_quadEmitFP == NULL) {
                                    const char *home = getenv("HOME");
                                    if (home != NULL && home[0]) {
                                        char path[1024];
                                        Com_sprintf(path, sizeof(path),
                                                    "%s/Documents/baseq3/metalshader.log", home);
                                        s_quadEmitFP = fopen(path, "a");
                                    }
                                }
                                if (s_quadEmitFP != NULL) {
                                    static int s_quadEmitCount = 0;
                                    if (s_quadEmitCount < 20) {
                                        fprintf(s_quadEmitFP,
                                            "[QUAD-EMIT] tex='%s' handle=%u customShader=%d "
                                            "blendMode=%d tcModCount=%d "
                                            "tcGenEnv=%d deformWaveFunc=%d deformWaveBase=%.3f "
                                            "baseFlags=0x%x finalFlags=0x%x renderfx=0x%x\n",
                                            texName, textureHandle, sceneEntity->entity.customShader,
                                            tex ? tex->blendMode : -1,
                                            tex ? (int)tex->tcModCount : -1,
                                            tex ? tex->tcGenEnv : -1,
                                            tex ? (int)tex->deformWaveFunc : -1,
                                            tex ? tex->deformWaveBase : 0.0f,
                                            baseDrawFlags, drawFlags,
                                            sceneEntity->entity.renderfx);
                                        fflush(s_quadEmitFP);
                                        s_quadEmitCount++;
                                    }
                                }
                            }
                        }
                        /* === end [QUAD-EMIT] runtime trace ====================== */
                        if (shaderNameForStages != NULL) {
                            EmitMetalEntityStageAudit(shaderNameForStages, "model");
                        } else {
                            EmitMetalEntityStageAuditForHandle(textureHandle, "model");
                        }
                        if (MetalVerboseAuditEnabled() && MetalRenderAuditEnabled()) {
                            const metalTexture_t *tex = FindTextureByHandle(textureHandle);
                            static int s_entityBlendLog = 0;
                            if (s_entityBlendLog < 5 && tex != NULL) {
                                ri.Printf(PRINT_DEVELOPER, "Metal entity blend: tex='%s' bm=%d flags=0x%x\n",
                                          tex->name, tex->blendMode, drawFlags);
                                s_entityBlendLog++;
                            }
                        }
                    }

                    for (vertexIndex = 0; vertexIndex < surface->numVerts; ++vertexIndex) {
                        vec3_t localPosition;
                        vec3_t worldPosition;
                        const md3XyzNormal_t *currentVertex = &currentFrameVerts[vertexIndex];
                        const md3XyzNormal_t *oldVertex = &oldFrameVerts[vertexIndex];
                        Q3MetalEntityVertex *outVertex = &s_entityVertices[entityVertexCursor++];

                        localPosition[0] = (frontlerp * currentVertex->xyz[0] + backlerp * oldVertex->xyz[0]) * MD3_XYZ_SCALE;
                        localPosition[1] = (frontlerp * currentVertex->xyz[1] + backlerp * oldVertex->xyz[1]) * MD3_XYZ_SCALE;
                        localPosition[2] = (frontlerp * currentVertex->xyz[2] + backlerp * oldVertex->xyz[2]) * MD3_XYZ_SCALE;

                        worldPosition[0] = effectiveOrigin[0]
                            + effectiveAxis[0][0] * localPosition[0]
                            + effectiveAxis[1][0] * localPosition[1]
                            + effectiveAxis[2][0] * localPosition[2];
                        worldPosition[1] = effectiveOrigin[1]
                            + effectiveAxis[0][1] * localPosition[0]
                            + effectiveAxis[1][1] * localPosition[1]
                            + effectiveAxis[2][1] * localPosition[2];
                        worldPosition[2] = effectiveOrigin[2]
                            + effectiveAxis[0][2] * localPosition[0]
                            + effectiveAxis[1][2] * localPosition[1]
                            + effectiveAxis[2][2] * localPosition[2];

                        outVertex->position[0] = worldPosition[0];
                        outVertex->position[1] = worldPosition[1];
                        outVertex->position[2] = worldPosition[2];
                        outVertex->lightmapTexCoord[0] = 0.0f;
                        outVertex->lightmapTexCoord[1] = 0.0f;
                        outVertex->texCoord[0] = st[vertexIndex].st[0];
                        outVertex->texCoord[1] = st[vertexIndex].st[1];

                        /* Per-vertex Lambert diffuse from BSP lightgrid.
                         * 1. Decode MD3 lat/long normal (2 bytes packed).
                         *    `currentVertex->normal` is stored as
                         *    high=lat, low=long in Q3's short format.
                         * 2. Rotate to world space by entity axis.
                         * 3. Lambert: N·L clamped to 0.
                         * 4. diffuse = ambient + directed * NdotL,
                         *    modulated by shaderRGBA (entityColor). */
                        {
                            int latByte = (currentVertex->normal >> 8) & 0xff;
                            int lngByte = currentVertex->normal & 0xff;
                            float latRad = latByte * ((float)M_PI * 2.0f / 255.0f);
                            float lngRad = lngByte * ((float)M_PI * 2.0f / 255.0f);
                            vec3_t localN, worldN;
                            float ndotl, rgb0, rgb1, rgb2;

                            localN[0] = cosf(latRad) * sinf(lngRad);
                            localN[1] = sinf(latRad) * sinf(lngRad);
                            localN[2] = cosf(lngRad);

                            worldN[0] = effectiveAxis[0][0] * localN[0]
                                      + effectiveAxis[1][0] * localN[1]
                                      + effectiveAxis[2][0] * localN[2];
                            worldN[1] = effectiveAxis[0][1] * localN[0]
                                      + effectiveAxis[1][1] * localN[1]
                                      + effectiveAxis[2][1] * localN[2];
                            worldN[2] = effectiveAxis[0][2] * localN[0]
                                      + effectiveAxis[1][2] * localN[1]
                                      + effectiveAxis[2][2] * localN[2];

                            /* Defensive normalize. localN is unit by
                             * construction (sin²+cos²=1), but cgame's
                             * entity.axis can drift out of orthonormality
                             * over time — the rotated worldN ends up
                             * slightly >1 or <1 and Lambert's N·L
                             * produces clamped/bogus values on those
                             * entities. VectorNormalize returns early
                             * on zero-length vectors so it's safe. */
                            VectorNormalize(worldN);

                            /* Pass the normalized world-space normal down
                             * to the shader so tcGen environment can use
                             * smooth per-vertex normals instead of flat
                             * faceted dfdx/dfdy derivatives on quad-shell
                             * / regen / battlesuit reflections. */
                            outVertex->normal[0] = worldN[0];
                            outVertex->normal[1] = worldN[1];
                            outVertex->normal[2] = worldN[2];

                            ndotl = worldN[0] * entityLightDir[0]
                                  + worldN[1] * entityLightDir[1]
                                  + worldN[2] * entityLightDir[2];
                            if (ndotl < 0.0f) ndotl = 0.0f;

                            if (surfaceExplicitIdentityFullbright) {
                                rgb0 = entityColor[0];
                                rgb1 = entityColor[1];
                                rgb2 = entityColor[2];
                            } else {
                                rgb0 = (entityAmbient[0] + entityDirected[0] * ndotl) * entityColor[0];
                                rgb1 = (entityAmbient[1] + entityDirected[1] * ndotl) * entityColor[1];
                                rgb2 = (entityAmbient[2] + entityDirected[2] * ndotl) * entityColor[2];
                                if (rgb0 > 1.0f) rgb0 = 1.0f;
                                if (rgb1 > 1.0f) rgb1 = 1.0f;
                                if (rgb2 > 1.0f) rgb2 = 1.0f;
                            }

                            outVertex->color[0] = rgb0;
                            outVertex->color[1] = rgb1;
                            outVertex->color[2] = rgb2;
                            outVertex->color[3] = entityColor[3];
                        }
                    }

                    for (triangleIndex = 0; triangleIndex < surface->numTriangles; ++triangleIndex) {
                        if (sceneEntity->mirrored) {
                            s_entityIndices[entityIndexCursor++] = baseVertex + triangles[triangleIndex].indexes[0];
                            s_entityIndices[entityIndexCursor++] = baseVertex + triangles[triangleIndex].indexes[2];
                            s_entityIndices[entityIndexCursor++] = baseVertex + triangles[triangleIndex].indexes[1];
                        } else {
                            s_entityIndices[entityIndexCursor++] = baseVertex + triangles[triangleIndex].indexes[0];
                            s_entityIndices[entityIndexCursor++] = baseVertex + triangles[triangleIndex].indexes[1];
                            s_entityIndices[entityIndexCursor++] = baseVertex + triangles[triangleIndex].indexes[2];
                        }
                    }

                    const metalTexture_t *resolvedTexture = FindTextureByHandle(textureHandle);
                    /* Match the measurement pass: custom-skin surfaces retain
                     * their existing single-stage path unless customShader
                     * overrides the skin. Never emit unbudgeted stage draws. */
                    if ((sceneEntity->entity.customShader != 0 || sceneEntity->entity.customSkin == 0) &&
                        resolvedTexture != NULL && EntityShaderHasAnimatedStages(resolvedTexture->name)) {
                        const metalShaderMap_t *entry = EntityShaderLookupEntryCached(resolvedTexture->name);
                        float shaderTime = fmaxf((float)(s_entitySceneTimeSeconds - sceneEntity->entity.shaderTime.f), 0.0f);
                        for (int si = 0; entry != NULL && si < entry->stageCount; ++si) {
                            qhandle_t stageHandle = RegisterSpriteStageTexture(textureHandle, si, shaderTime);
                            if (stageHandle == 0) continue;
                            s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                            s_entityDraws[entityDrawCursor].indexCount = entityIndexCursor - firstIndex;
                            s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)stageHandle;
                            s_entityDraws[entityDrawCursor].flags = MetalEntityDrawFlagsForSceneEntity(
                                sceneEntity, EntityFlagsForTexture(stageHandle, baseDrawFlags, qfalse));
                            s_entityDraws[entityDrawCursor].fogIndex = entityFogIndex;
                            SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity, stageHandle);
                            entityDrawCursor++;
                        }
                    } else if (shaderNameForStages != NULL &&
                        EntityPickupStageDrawCount(shaderNameForStages) > 0) {
                        const metalShaderMap_t *entry = EntityShaderLookupEntryCached(shaderNameForStages);
                        int si;
                        for (si = 0; entry != NULL && si < entry->stageCount; ++si) {
                            qhandle_t stageHandle = RegisterEntityStageTexture(shaderNameForStages, si);
                            if (stageHandle == 0) continue;
                            s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                            s_entityDraws[entityDrawCursor].indexCount = entityIndexCursor - firstIndex;
                            s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)stageHandle;
                            s_entityDraws[entityDrawCursor].flags =
                                MetalEntityDrawFlagsForSceneEntity(
                                    sceneEntity,
                                    EntityFlagsForTexture(stageHandle, baseDrawFlags, qfalse));
                            s_entityDraws[entityDrawCursor].fogIndex = entityFogIndex;
                            SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity, stageHandle);
                            entityDrawCursor += 1;
                        }
                    } else {
                        s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                        s_entityDraws[entityDrawCursor].indexCount = entityIndexCursor - firstIndex;
                        s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)textureHandle;
                        s_entityDraws[entityDrawCursor].flags =
                            MetalEntityDrawFlagsForSceneEntity(sceneEntity, drawFlags);
                        s_entityDraws[entityDrawCursor].fogIndex = entityFogIndex;
                        SetEntityDrawColor(entityDrawCursor, &sceneEntity->entity, textureHandle);
                        entityDrawCursor += 1;
                    }

                    surface = (const md3Surface_t *)((const byte *)surface + surface->ofsEnd);
                }
            }

            /* Scene polys: triangle-fan emission. Each poly's vertices
             * are already in world space. We fan from vertex 0: triangles
             * (0,1,2), (0,2,3), (0,3,4)... — (numVerts-2) triangles. Blend
             * follows the shader's blendMode like sprites. Alpha for
             * transparency (typical for shadow blobs, bullet marks) and
             * additive for muzzle-flare polys all fall out of the
             * blendMode lookup on the poly's shader. */
            {
                int polyOut;
                for (polyOut = 0; polyOut < s_scenePolyCount; ++polyOut) {
                    const metalScenePoly_t *poly = &s_scenePolys[polyOut];
                    int nv = poly->numVerts;
                    uint32_t baseVertex;
                    uint32_t firstIndex;
                    int vi, ti;
                    const metalTexture_t *ptex;
                    uint32_t polyFlags = 0;

                    if (nv < 3) continue;
                    baseVertex = entityVertexCursor;
                    firstIndex = entityIndexCursor;

                    for (vi = 0; vi < nv; ++vi) {
                        const polyVert_t *src = &s_scenePolyVerts[poly->firstVert + vi];
                        Q3MetalEntityVertex *dst = &s_entityVertices[baseVertex + vi];
                        dst->position[0] = src->xyz[0];
                        dst->position[1] = src->xyz[1];
                        dst->position[2] = src->xyz[2];
                        dst->lightmapTexCoord[0] = 0.0f;
                        dst->lightmapTexCoord[1] = 0.0f;
                        dst->texCoord[0] = src->st[0];
                        dst->texCoord[1] = src->st[1];
                        dst->color[0] = (float)src->modulate.rgba[0] / 255.0f;
                        dst->color[1] = (float)src->modulate.rgba[1] / 255.0f;
                        dst->color[2] = (float)src->modulate.rgba[2] / 255.0f;
                        dst->color[3] = (float)src->modulate.rgba[3] / 255.0f;
                        dst->normal[0] = 0.0f;
                        dst->normal[1] = 0.0f;
                        dst->normal[2] = 0.0f;
                    }
                    for (ti = 0; ti < nv - 2; ++ti) {
                        s_entityIndices[entityIndexCursor + ti * 3 + 0] = baseVertex;
                        s_entityIndices[entityIndexCursor + ti * 3 + 1] = baseVertex + ti + 1;
                        s_entityIndices[entityIndexCursor + ti * 3 + 2] = baseVertex + ti + 2;
                    }

                    /* Tag scene-poly draws so Swift entity pass can apply
                     * scene-poly-specific state (no dlight amplification,
                     * no ndotl lighting — cgame has already computed the
                     * vertex modulate). No rgbGen/alphaGen overrides:
                     * the shader's resolved genMode flows through verbatim
                     * per TASK PART 3 "use EXACT data from cgame." */
                    polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_SCENE_POLY;

                    ptex = FindTextureByHandle(poly->shader);
                    if (ptex != NULL) {
                        if (ptex->polygonOffset) polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_POLYGON_OFFSET;
                        if (ptex->blendMode == 1) polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE;
                        else if (ptex->blendMode == 2) polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_ALPHA;
                        else if (ptex->blendMode == 3) polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_FILTER;
                        else if (ptex->blendMode == 4) polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT;
                        else if (ptex->blendMode == 5) polyFlags |= Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL;
                        /* Unresolved blend = upstream default shader = OPAQUE
                         * (GL_ONE/GL_ZERO). No flag set → opaque pipeline. */
                    }
                    EmitMetalEntityStageAuditForHandle((qhandle_t)poly->shader, "poly");

                    /* One-shot audit: log the first time each distinct
                     * poly shader routes through here. Grep the capture
                     * log for '[decal-audit]' to confirm blood vs
                     * bullet-mark vs markShadow land on the expected
                     * blendMode + drawflag combination. */
                    {
                        static qhandle_t s_auditSeen[64];
                        static int s_auditCount = 0;
                        qboolean isNew = qtrue;
                        for (int i = 0; i < s_auditCount; i++) {
                            if (s_auditSeen[i] == poly->shader) { isNew = qfalse; break; }
                        }
                        if (MetalVerboseAuditEnabled() && isNew && s_auditCount < 64) {
                            s_auditSeen[s_auditCount++] = poly->shader;
                            ri.Printf(PRINT_ALL,
                                "[decal-audit] shader=%d name='%s' blendMode=%d rgbGen=%d polyFlags=0x%X\n",
                                (int)poly->shader,
                                ptex ? ptex->name : "(no-tex)",
                                ptex ? (int)ptex->blendMode : -1,
                                ptex ? (int)ptex->rgbGen    : -1,
                                (unsigned)polyFlags);
                        }
                    }

                    s_entityDraws[entityDrawCursor].firstIndex = firstIndex;
                    s_entityDraws[entityDrawCursor].indexCount = (uint32_t)((nv - 2) * 3);
                    s_entityDraws[entityDrawCursor].textureHandle = (uint32_t)poly->shader;
                    s_entityDraws[entityDrawCursor].flags = polyFlags;
                    s_entityDraws[entityDrawCursor].fogIndex = poly->fogIndex;
                    /* Scene polys (RE_AddPolyToScene) carry per-vertex
                     * polyVert_t.modulate already; rgbGen=entity isn't a
                     * concept here. Default the per-draw entityColor to
                     * white so any oneMinusEntity/entity stage on the
                     * shader returns identity. */
                    SetEntityDrawColor(entityDrawCursor, NULL, (qhandle_t)poly->shader);

                    entityVertexCursor += (uint32_t)nv;
                    entityIndexCursor += (uint32_t)((nv - 2) * 3);
                    entityDrawCursor += 1;
                }
            }

            s_entityVertexCount = entityVertexCursor;
            s_entityIndexCount = entityIndexCursor;
            s_entityDrawCount = entityDrawCursor;
        }
    }

    /* Append the intake lights for this scene to the per-frame light
     * pool so Swift can bind [lightFirst .. lightFirst+lightCount]
     * per scene. The intake buffer s_sceneLights resets on next
     * ClearScene; the per-frame pool does not until RE_BeginFrame. */
    if (s_sceneLightCount > 0 &&
        s_frameLightCount + s_sceneLightCount <= Q3_METAL_MAX_LIGHTS * Q3_METAL_MAX_SCENES) {
        Com_Memcpy(&s_frameLights[s_frameLightCount],
                   s_sceneLights,
                   sizeof(Q3MetalLight) * s_sceneLightCount);
        s_frameLightCount += s_sceneLightCount;
    }

    /* Push the scene snapshot. Viewport is verbatim from fd — cgame
     * already called CG_AdjustFrom640 in CG_Draw3DModel to scale into
     * pixel coords. Swift clamps to drawable bounds. Overflow past
     * Q3_METAL_MAX_SCENES is a hard drop; log once and move on. */
    if (s_sceneSnapshotCount < Q3_METAL_MAX_SCENES) {
        Q3MetalSceneSnapshot *scene = &s_sceneSnapshots[s_sceneSnapshotCount];
        scene->viewportX = (uint32_t)(fd->x < 0 ? 0 : fd->x);
        scene->viewportY = (uint32_t)(fd->y < 0 ? 0 : fd->y);
        scene->viewportWidth = (uint32_t)(fd->width < 0 ? 0 : fd->width);
        scene->viewportHeight = (uint32_t)(fd->height < 0 ? 0 : fd->height);
        scene->viewOrigin[0] = vieworg[0];
        scene->viewOrigin[1] = vieworg[1];
        scene->viewOrigin[2] = vieworg[2];
        scene->viewAxis[0] = axis0[0]; scene->viewAxis[1] = axis0[1]; scene->viewAxis[2] = axis0[2];
        scene->viewAxis[3] = axis1[0]; scene->viewAxis[4] = axis1[1]; scene->viewAxis[5] = axis1[2];
        scene->viewAxis[6] = axis2[0]; scene->viewAxis[7] = axis2[1]; scene->viewAxis[8] = axis2[2];
        scene->fovX = fovX;
        scene->fovY = fovY;
        scene->rdflags = (uint32_t)fd->rdflags;
        scene->entityCommandFirst = sceneEntityCommandFirst;
        scene->entityCommandCount = s_entityDrawCount - sceneEntityCommandFirst;
        scene->lightFirst = sceneLightFirst;
        scene->lightCount = s_sceneLightCount;
        /* clearColor only matters for scene 0; sub-scenes use loadAction=.load */
        scene->clearColor[0] = s_frameSnapshot.clearColor[0];
        scene->clearColor[1] = s_frameSnapshot.clearColor[1];
        scene->clearColor[2] = s_frameSnapshot.clearColor[2];
        scene->clearColor[3] = s_frameSnapshot.clearColor[3];
        s_sceneSnapshotCount += 1;
    }

    s_frameSnapshot.entityVertexCount = s_entityVertexCount;
    s_frameSnapshot.entityIndexCount = s_entityIndexCount;
    s_frameSnapshot.entityCommandCount = s_entityDrawCount;
    s_frameSnapshot.lightCount = s_frameLightCount;
    s_frameSnapshot.sceneCount = s_sceneSnapshotCount;
    if (MetalRenderAuditEnabled() && (s_sceneLogCounter % 60) == 0) {
        uint32_t i;
        ri.Printf(PRINT_ALL,
            "Metal scene frame: scenes=%u totalEntCmds=%u totalLights=%u\n",
            s_sceneSnapshotCount, s_entityDrawCount, s_frameLightCount);
        for (i = 0; i < s_sceneSnapshotCount; ++i) {
            const Q3MetalSceneSnapshot *s = &s_sceneSnapshots[i];
            ri.Printf(PRINT_ALL,
                "  scene[%u]: rdflags=0x%x viewport=%ux%u@%u,%u fov=%.1fx%.1f ents=%u lights=%u\n",
                i, s->rdflags, s->viewportWidth, s->viewportHeight,
                s->viewportX, s->viewportY, s->fovX, s->fovY,
                s->entityCommandCount, s->lightCount);
        }
    }
}

static void RE_SetColor(const float *rgba) {
    if (rgba == NULL) {
        s_currentColor[0] = 1.0f;
        s_currentColor[1] = 1.0f;
        s_currentColor[2] = 1.0f;
        s_currentColor[3] = 1.0f;
        return;
    }

    CopyColor(s_currentColor, rgba);
}

static void RE_StretchPic(float x, float y, float w, float h, float s1, float t1, float s2, float t2, qhandle_t hShader) {
    Q3MetalDrawCmd *draw;
    qhandle_t textureHandle = hShader > 0 ? hShader : EnsureWhiteTexture();
    metalTexture_t *tex = FindTextureByHandle(textureHandle);

    if (s_drawCount >= Q3_METAL_MAX_DRAWS || s_vertexCount + 6 > Q3_METAL_MAX_VERTICES) {
        return;
    }

    draw = &s_draws[s_drawCount++];
    draw->firstVertex = s_vertexCount;
    draw->vertexCount = 6;
    draw->textureHandle = (uint32_t)textureHandle;
    draw->blendMode = (uint32_t)(tex ? tex->blendMode : 0);

    PushStretchPicVertex(x, y, s1, t1, s_currentColor);
    PushStretchPicVertex(x + w, y, s2, t1, s_currentColor);
    PushStretchPicVertex(x, y + h, s1, t2, s_currentColor);

    PushStretchPicVertex(x + w, y, s2, t1, s_currentColor);
    PushStretchPicVertex(x + w, y + h, s2, t2, s_currentColor);
    PushStretchPicVertex(x, y + h, s1, t2, s_currentColor);
}
static void RE_StretchRaw(int x, int y, int w, int h, int cols, int rows, byte *data, int client, qboolean dirty) {}
static void RE_UploadCinematic(int w, int h, int cols, int rows, byte *data, int client, qboolean dirty) {}

static void RE_BeginFrame(stereoFrame_t stereoFrame) {
    s_vertexCount = 0;
    s_drawCount = 0;
    s_frameSnapshot.vertexCount = 0;
    s_frameSnapshot.commandCount = 0;
    s_frameSnapshot.worldVertexCount = 0;
    s_frameSnapshot.worldIndexCount = 0;
    s_frameSnapshot.worldCommandCount = 0;
    s_frameSnapshot.worldGeneration = s_world.generation;
    s_frameSnapshot.entityVertexCount = 0;
    s_frameSnapshot.entityIndexCount = 0;
    s_frameSnapshot.entityCommandCount = 0;
    /* Multi-scene: reset the per-frame scene pool + entity pool cursors.
     * Each subsequent RE_RenderScene call appends one scene and its
     * entity/light ranges. Swift iterates scenes[0..sceneCount] and
     * renders each with setViewport + setScissorRect. */
    s_sceneSnapshotCount = 0;
    s_entityVertexCount = 0;
    s_entityIndexCount = 0;
    s_entityDrawCount = 0;
    s_frameLightCount = 0;
    s_frameSnapshot.sceneCount = 0;
    s_frameSnapshot.lightCount = 0;
    s_frameSnapshot.shaderTime = 0.0f;
    s_framePortalSurfaceCount = 0;
}

static void RE_EndFrame(int *frontEndMsec, int *backEndMsec) {
    s_frameSnapshot.frameNumber += 1;
    s_frameSnapshot.vertexCount = s_vertexCount;
    s_frameSnapshot.commandCount = s_drawCount;
    if (frontEndMsec) *frontEndMsec = 0;
    if (backEndMsec) *backEndMsec = 0;
}

/* =================================================================
 * R_MarkFragments — verbatim port of ioquake3 renderer/tr_marks.c
 * Operates against the parallel bspMnode_t/bspMsurface_t tree built
 * in LoadWorldMapData via BspLoad(). Structure layouts and control
 * flow match upstream exactly (R_ChopPolyBehindPlane, R_BoxSurfaces_r,
 * R_AddMarkFragments, R_MarkFragments).
 * ================================================================= */

#define BSP_MARK_MAX_VERTS_ON_POLY 64
#define BSP_MARK_SIDE_FRONT 0
#define BSP_MARK_SIDE_BACK  1
#define BSP_MARK_SIDE_ON    2
#define BSP_MARK_MARKER_OFFSET 0

static void BspChopPolyBehindPlane(int numInPoints, vec3_t inPoints[BSP_MARK_MAX_VERTS_ON_POLY],
                                   int *numOutPoints, vec3_t outPoints[BSP_MARK_MAX_VERTS_ON_POLY],
                                   vec3_t normal, vec_t dist, vec_t epsilon) {
    float dists[BSP_MARK_MAX_VERTS_ON_POLY+4];
    int sides[BSP_MARK_MAX_VERTS_ON_POLY+4];
    int counts[3];
    float dot;
    int i, j;
    float *p1, *p2, *clip;
    float d;

    if (numInPoints >= BSP_MARK_MAX_VERTS_ON_POLY - 2) { *numOutPoints = 0; return; }

    counts[0] = counts[1] = counts[2] = 0;
    dists[0] = 0.0f;
    sides[0] = 0;

    for (i = 0; i < numInPoints; i++) {
        dot = DotProduct(inPoints[i], normal);
        dot -= dist;
        dists[i] = dot;
        if (dot > epsilon) sides[i] = BSP_MARK_SIDE_FRONT;
        else if (dot < -epsilon) sides[i] = BSP_MARK_SIDE_BACK;
        else sides[i] = BSP_MARK_SIDE_ON;
        counts[sides[i]]++;
    }
    sides[i] = sides[0];
    dists[i] = dists[0];

    *numOutPoints = 0;
    if (!counts[0]) return;
    if (!counts[1]) {
        *numOutPoints = numInPoints;
        Com_Memcpy(outPoints, inPoints, numInPoints * sizeof(vec3_t));
        return;
    }

    for (i = 0; i < numInPoints; i++) {
        p1 = inPoints[i];
        clip = outPoints[*numOutPoints];
        if (sides[i] == BSP_MARK_SIDE_ON) {
            VectorCopy(p1, clip);
            (*numOutPoints)++;
            continue;
        }
        if (sides[i] == BSP_MARK_SIDE_FRONT) {
            VectorCopy(p1, clip);
            (*numOutPoints)++;
            clip = outPoints[*numOutPoints];
        }
        if (sides[i+1] == BSP_MARK_SIDE_ON || sides[i+1] == sides[i]) continue;
        p2 = inPoints[(i+1) % numInPoints];
        d = dists[i] - dists[i+1];
        dot = (d == 0) ? 0.0f : (dists[i] / d);
        for (j = 0; j < 3; j++)
            clip[j] = p1[j] + dot * (p2[j] - p1[j]);
        (*numOutPoints)++;
    }
}

static void BspBoxSurfaces_r(bspMnode_t *node, vec3_t mins, vec3_t maxs,
                             bspSurfaceType_t **list, int listsize, int *listlength, vec3_t dir) {
    int s, c;
    bspMsurface_t *surf, **mark;

    while (node->contents == CONTENTS_NODE) {
        s = BoxOnPlaneSide(mins, maxs, node->plane);
        if (s == 1) {
            node = node->children[0];
        } else if (s == 2) {
            node = node->children[1];
        } else {
            BspBoxSurfaces_r(node->children[0], mins, maxs, list, listsize, listlength, dir);
            node = node->children[1];
        }
    }

    mark = node->firstmarksurface;
    c = node->nummarksurfaces;
    while (c--) {
        if (*listlength >= listsize) break;
        surf = *mark;
        if (surf->shader &&
            ((surf->shader->surfaceFlags & (SURF_NOIMPACT | SURF_NOMARKS)) ||
             (surf->shader->contentFlags & CONTENTS_FOG))) {
            surf->viewCount = s_bspViewCount;
        } else if (*(surf->data) == BSP_SF_FACE) {
            s = BoxOnPlaneSide(mins, maxs, &((bspSrfSurfaceFace_t *)surf->data)->plane);
            if (s == 1 || s == 2) {
                surf->viewCount = s_bspViewCount;
            } else if (DotProduct(((bspSrfSurfaceFace_t *)surf->data)->plane.normal, dir) > -0.5) {
                surf->viewCount = s_bspViewCount;
            }
        } else if (*(bspSurfaceType_t *)(surf->data) != BSP_SF_GRID &&
                   *(bspSurfaceType_t *)(surf->data) != BSP_SF_TRIANGLES) {
            surf->viewCount = s_bspViewCount;
        }
        if (surf->viewCount != s_bspViewCount) {
            surf->viewCount = s_bspViewCount;
            list[*listlength] = (bspSurfaceType_t *)surf->data;
            (*listlength)++;
        }
        mark++;
    }
}

static void BspAddMarkFragments(int numClipPoints, vec3_t clipPoints[2][BSP_MARK_MAX_VERTS_ON_POLY],
                                int numPlanes, vec3_t *normals, float *dists,
                                int maxPoints, vec3_t pointBuffer,
                                int maxFragments, markFragment_t *fragmentBuffer,
                                int *returnedPoints, int *returnedFragments,
                                vec3_t mins, vec3_t maxs) {
    int pingPong, i;
    markFragment_t *mf;

    pingPong = 0;
    for (i = 0; i < numPlanes; i++) {
        BspChopPolyBehindPlane(numClipPoints, clipPoints[pingPong],
                               &numClipPoints, clipPoints[!pingPong],
                               normals[i], dists[i], 0.5);
        pingPong ^= 1;
        if (numClipPoints == 0) break;
    }
    if (numClipPoints == 0) return;
    if (numClipPoints + (*returnedPoints) > maxPoints) return;

    mf = fragmentBuffer + (*returnedFragments);
    mf->firstPoint = (*returnedPoints);
    mf->numPoints = numClipPoints;
    Com_Memcpy(pointBuffer + (*returnedPoints) * 3, clipPoints[pingPong],
               numClipPoints * sizeof(vec3_t));
    (*returnedPoints) += numClipPoints;
    (*returnedFragments)++;
    (void)mins; (void)maxs;
}

static int R_MarkFragments(int numPoints, const vec3_t *points, const vec3_t projection,
                           int maxPoints, vec3_t pointBuffer, int maxFragments,
                           markFragment_t *fragmentBuffer) {
    int numsurfaces, numPlanes;
    int i, j, k, m, n;
    bspSurfaceType_t *surfaces[64];
    vec3_t mins, maxs;
    int returnedFragments;
    int returnedPoints;
    vec3_t normals[BSP_MARK_MAX_VERTS_ON_POLY+2];
    float dists[BSP_MARK_MAX_VERTS_ON_POLY+2];
    vec3_t clipPoints[2][BSP_MARK_MAX_VERTS_ON_POLY];
    int numClipPoints;
    float *v;
    bspSrfGridMesh_t *cv;
    drawVert_t *dv;
    vec3_t normal;
    vec3_t projectionDir;
    vec3_t v1, v2;
    int *indexes;

    if (numPoints <= 0) return 0;
    if (!s_bspWorld.loaded || s_bspWorld.nodes == NULL) return 0;

    s_bspViewCount++;

    VectorNormalize2(projection, projectionDir);
    ClearBounds(mins, maxs);
    for (i = 0; i < numPoints; i++) {
        vec3_t temp;
        AddPointToBounds(points[i], mins, maxs);
        VectorAdd(points[i], projection, temp);
        AddPointToBounds(temp, mins, maxs);
        VectorMA(points[i], -20, projectionDir, temp);
        AddPointToBounds(temp, mins, maxs);
    }

    if (numPoints > BSP_MARK_MAX_VERTS_ON_POLY) numPoints = BSP_MARK_MAX_VERTS_ON_POLY;
    for (i = 0; i < numPoints; i++) {
        VectorSubtract(points[(i+1)%numPoints], points[i], v1);
        VectorAdd(points[i], projection, v2);
        VectorSubtract(points[i], v2, v2);
        CrossProduct(v1, v2, normals[i]);
        VectorNormalizeFast(normals[i]);
        dists[i] = DotProduct(normals[i], points[i]);
    }
    VectorCopy(projectionDir, normals[numPoints]);
    dists[numPoints] = DotProduct(normals[numPoints], points[0]) - 32;
    VectorCopy(projectionDir, normals[numPoints+1]);
    VectorInverse(normals[numPoints+1]);
    dists[numPoints+1] = DotProduct(normals[numPoints+1], points[0]) - 20;
    numPlanes = numPoints + 2;

    numsurfaces = 0;
    BspBoxSurfaces_r(s_bspWorld.nodes, mins, maxs, surfaces, 64, &numsurfaces, projectionDir);

    returnedPoints = 0;
    returnedFragments = 0;

    for (i = 0; i < numsurfaces; i++) {
        if (*surfaces[i] == BSP_SF_GRID) {
            cv = (bspSrfGridMesh_t *)surfaces[i];
            for (m = 0; m < cv->height - 1; m++) {
                for (n = 0; n < cv->width - 1; n++) {
                    numClipPoints = 3;
                    dv = cv->verts + m * cv->width + n;

                    VectorCopy(dv[0].xyz, clipPoints[0][0]);
                    VectorMA(clipPoints[0][0], BSP_MARK_MARKER_OFFSET, dv[0].normal, clipPoints[0][0]);
                    VectorCopy(dv[cv->width].xyz, clipPoints[0][1]);
                    VectorMA(clipPoints[0][1], BSP_MARK_MARKER_OFFSET, dv[cv->width].normal, clipPoints[0][1]);
                    VectorCopy(dv[1].xyz, clipPoints[0][2]);
                    VectorMA(clipPoints[0][2], BSP_MARK_MARKER_OFFSET, dv[1].normal, clipPoints[0][2]);
                    VectorSubtract(clipPoints[0][0], clipPoints[0][1], v1);
                    VectorSubtract(clipPoints[0][2], clipPoints[0][1], v2);
                    CrossProduct(v1, v2, normal);
                    VectorNormalizeFast(normal);
                    if (DotProduct(normal, projectionDir) < -0.1) {
                        BspAddMarkFragments(numClipPoints, clipPoints,
                                            numPlanes, normals, dists,
                                            maxPoints, pointBuffer,
                                            maxFragments, fragmentBuffer,
                                            &returnedPoints, &returnedFragments, mins, maxs);
                        if (returnedFragments == maxFragments) return returnedFragments;
                    }

                    VectorCopy(dv[1].xyz, clipPoints[0][0]);
                    VectorMA(clipPoints[0][0], BSP_MARK_MARKER_OFFSET, dv[1].normal, clipPoints[0][0]);
                    VectorCopy(dv[cv->width].xyz, clipPoints[0][1]);
                    VectorMA(clipPoints[0][1], BSP_MARK_MARKER_OFFSET, dv[cv->width].normal, clipPoints[0][1]);
                    VectorCopy(dv[cv->width+1].xyz, clipPoints[0][2]);
                    VectorMA(clipPoints[0][2], BSP_MARK_MARKER_OFFSET, dv[cv->width+1].normal, clipPoints[0][2]);
                    VectorSubtract(clipPoints[0][0], clipPoints[0][1], v1);
                    VectorSubtract(clipPoints[0][2], clipPoints[0][1], v2);
                    CrossProduct(v1, v2, normal);
                    VectorNormalizeFast(normal);
                    if (DotProduct(normal, projectionDir) < -0.05) {
                        BspAddMarkFragments(numClipPoints, clipPoints,
                                            numPlanes, normals, dists,
                                            maxPoints, pointBuffer,
                                            maxFragments, fragmentBuffer,
                                            &returnedPoints, &returnedFragments, mins, maxs);
                        if (returnedFragments == maxFragments) return returnedFragments;
                    }
                }
            }
        } else if (*surfaces[i] == BSP_SF_FACE) {
            bspSrfSurfaceFace_t *surf = (bspSrfSurfaceFace_t *)surfaces[i];
            if (DotProduct(surf->plane.normal, projectionDir) > -0.5) continue;
            indexes = (int *)((byte *)surf + surf->ofsIndices);
            for (k = 0; k < surf->numIndices; k += 3) {
                for (j = 0; j < 3; j++) {
                    v = &surf->points[0][0] + BSP_VERTEXSIZE * indexes[k+j];
                    VectorMA(v, BSP_MARK_MARKER_OFFSET, surf->plane.normal, clipPoints[0][j]);
                }
                BspAddMarkFragments(3, clipPoints,
                                    numPlanes, normals, dists,
                                    maxPoints, pointBuffer,
                                    maxFragments, fragmentBuffer,
                                    &returnedPoints, &returnedFragments, mins, maxs);
                if (returnedFragments == maxFragments) return returnedFragments;
            }
        } else if (*surfaces[i] == BSP_SF_TRIANGLES &&
                   r_marksOnTriangleMeshes != NULL && r_marksOnTriangleMeshes->integer) {
            bspSrfTriangles_t *surf = (bspSrfTriangles_t *)surfaces[i];
            for (k = 0; k < surf->numIndexes; k += 3) {
                for (j = 0; j < 3; j++) {
                    v = surf->verts[surf->indexes[k+j]].xyz;
                    VectorMA(v, BSP_MARK_MARKER_OFFSET, surf->verts[surf->indexes[k+j]].normal, clipPoints[0][j]);
                }
                BspAddMarkFragments(3, clipPoints,
                                    numPlanes, normals, dists,
                                    maxPoints, pointBuffer,
                                    maxFragments, fragmentBuffer,
                                    &returnedPoints, &returnedFragments, mins, maxs);
                if (returnedFragments == maxFragments) return returnedFragments;
            }
        }
    }
    return returnedFragments;
}
static int R_LerpTag(orientation_t *tag, qhandle_t handle, int startFrame, int endFrame, float frac, const char *tagName) {
    const metalModel_t *model;
    const md3Header_t *hdr;
    const md3Tag_t *tags;
    int numTags, tagIndex;
    const md3Tag_t *start, *end;
    int i;

    if (tag == NULL || tagName == NULL || tagName[0] == '\0') {
        return -1;
    }
    Com_Memset(tag, 0, sizeof(*tag));

    model = FindModelByHandle(handle);
    if (model == NULL || !model->inUse || model->md3 == NULL) {
        return -1;
    }
    hdr = model->md3;
    numTags = hdr->numTags;
    if (numTags <= 0) {
        return -1;
    }

    if (startFrame < 0 || startFrame >= hdr->numFrames) startFrame = 0;
    if (endFrame < 0 || endFrame >= hdr->numFrames) endFrame = 0;
    if (frac < 0.0f) frac = 0.0f;
    if (frac > 1.0f) frac = 1.0f;

    tags = (const md3Tag_t *)((const byte *)hdr + hdr->ofsTags);

    tagIndex = -1;
    for (i = 0; i < numTags; ++i) {
        if (!Q_stricmp(tags[i].name, tagName)) {
            tagIndex = i;
            break;
        }
    }
    if (tagIndex < 0) {
        return -1;
    }

    start = &tags[startFrame * numTags + tagIndex];
    end   = &tags[endFrame   * numTags + tagIndex];

    for (i = 0; i < 3; ++i) {
        tag->origin[i] = start->origin[i] + frac * (end->origin[i] - start->origin[i]);
        tag->axis[0][i] = start->axis[0][i] + frac * (end->axis[0][i] - start->axis[0][i]);
        tag->axis[1][i] = start->axis[1][i] + frac * (end->axis[1][i] - start->axis[1][i]);
        tag->axis[2][i] = start->axis[2][i] + frac * (end->axis[2][i] - start->axis[2][i]);
    }
    VectorNormalize(tag->axis[0]);
    VectorNormalize(tag->axis[1]);
    VectorNormalize(tag->axis[2]);

    return 0;
}
static void R_ModelBounds(qhandle_t model, vec3_t mins, vec3_t maxs) {
    /* Read the MD3's frame[0] bounds directly. CG_DrawHead relies on this
     * to compute the HUD portrait's camera-relative origin — a zeroed
     * return puts the head inside the near plane and nothing draws. */
    const metalModel_t *mdl;
    const md3Header_t *header;
    const md3Frame_t *frame;

    VectorClear(mins);
    VectorClear(maxs);

    mdl = FindModelByHandle(model);
    if (mdl == NULL || mdl->md3 == NULL) {
        return;
    }
    header = mdl->md3;
    if (header->numFrames <= 0) {
        return;
    }
    frame = (const md3Frame_t *)((const byte *)header + header->ofsFrames);
    VectorCopy(frame->bounds[0], mins);
    VectorCopy(frame->bounds[1], maxs);
}

static void RE_RemapShader(const char *oldShader, const char *newShader, const char *offsetTime) {}
static qboolean RE_GetEntityToken(char *buffer, int size) { return qfalse; }
static qboolean R_inPVS(const vec3_t p1, const vec3_t p2) {
    bspMnode_t *leaf1;
    bspMnode_t *leaf2;
    const byte *vis;
    if (!s_bspWorld.loaded || s_bspWorld.nodes == NULL) {
        return qfalse;
    }
    leaf1 = MetalWorldPointInLeaf(p1);
    leaf2 = MetalWorldPointInLeaf(p2);
    if (leaf1 == NULL || leaf2 == NULL) {
        return qfalse;
    }
    if (leaf1->cluster < 0 || leaf2->cluster < 0 ||
        leaf1->cluster >= s_bspWorld.numClusters ||
        leaf2->cluster >= s_bspWorld.numClusters) {
        return qfalse;
    }
    vis = MetalWorldClusterPVS(leaf1->cluster);
    if (vis == NULL) {
        return qfalse;
    }
    return (vis[leaf2->cluster >> 3] & (1 << (leaf2->cluster & 7))) ? qtrue : qfalse;
}

/* Video capture shared buffer.
 *
 * Swift's draw(in:) reads back the current Metal drawable after each
 * frame's commit into this buffer (BGRA, width*height*4 bytes) when
 * CL_VideoRecording() is active. The engine's per-frame
 * CL_TakeVideoFrame path then invokes RE_TakeVideoFrame below, which
 * converts the stashed BGRA into the packed RGB layout the AVI muxer
 * (code/client/cl_avi.c) expects.
 *
 * Single-producer (Swift main thread) / single-consumer (engine
 * thread): if a frame is not ready yet or sizes mismatch for one tick,
 * we still reuse the last captured frame (with conversion when needed)
 * instead of emitting a black output frame. */
#define Q3_METAL_VIDEO_MAX_DIM 8192
static byte  *s_videoCaptureBgra;
static size_t s_videoCaptureCapacity;
static int    s_videoCaptureWidth;
static int    s_videoCaptureHeight;
static int    s_videoCaptureHasFrame;
static int    s_videoCaptureReady;
static uint64_t s_videoCaptureMissedFrames;

/* Convert a BGRA frame to destination RGB while flipping Y. Supports
 * same-size fast path and fallback nearest-neighbor scaling when sizes
 * differ (e.g., capture path resize transitions).
 * src is tightly packed BGRA bytes, dst is tightly packed RGB bytes.
 * Dimensions must be valid and non-zero. */
static void RE_ConvertVideoFrame(const byte *src, int srcW, int srcH,
                                int dstW, int dstH, byte *dst) {
    int x, y;
    size_t row;
    int sx, sy;
    const byte *srcRow;
    const byte *s;
    byte *d;

    if (src == NULL || dst == NULL) {
        return;
    }
    if (srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0) {
        return;
    }

    if (srcW == dstW && srcH == dstH) {
        for (y = 0; y < dstH; ++y) {
            srcRow = &src[(size_t)(dstH - 1 - y) * (size_t)srcW * 4];
            d = &dst[(size_t)y * (size_t)dstW * 3];
            for (x = 0; x < dstW; ++x) {
                d[0] = srcRow[2];
                d[1] = srcRow[1];
                d[2] = srcRow[0];
                srcRow += 4;
                d += 3;
            }
        }
    } else {
        for (y = 0; y < dstH; ++y) {
            sy = (int)(((int64_t)y * srcH) / dstH);
            if (sy < 0) sy = 0;
            if (sy >= srcH) sy = srcH - 1;
            srcRow = &src[(size_t)sy * (size_t)srcW * 4];
            row = ((size_t)(dstH - 1 - y) * (size_t)dstW * 3);
            d = &dst[row];
            for (x = 0; x < dstW; ++x) {
                sx = (int)(((int64_t)x * srcW) / dstW);
                if (sx < 0) sx = 0;
                if (sx >= srcW) sx = srcW - 1;
                s = &srcRow[(size_t)sx * 4];
                d[0] = s[2];
                d[1] = s[1];
                d[2] = s[0];
                d += 3;
            }
        }
    }
}

/* Called by Swift after each drawable readback. Bytes are BGRA (Metal
 * native). bytesPerRow == width*4 (no padding). */
void Q3MetalRenderer_StoreVideoFrame(const uint8_t *bgra, int width, int height) {
    size_t n;
    byte *newBuffer;

    if (bgra == NULL || width <= 0 || height <= 0) return;
    if (width > Q3_METAL_VIDEO_MAX_DIM || height > Q3_METAL_VIDEO_MAX_DIM) return;
    if ((size_t)width > ((size_t)-1) / (size_t)height / 4u) return;

    n = (size_t)width * (size_t)height * 4u;
    if (n > s_videoCaptureCapacity) {
        newBuffer = (byte *)realloc(s_videoCaptureBgra, n);
        if (newBuffer == NULL) {
            s_videoCaptureReady = 0;
            s_videoCaptureWidth = 0;
            s_videoCaptureHeight = 0;
            return;
        }
        s_videoCaptureBgra = newBuffer;
        s_videoCaptureCapacity = n;
    }

    Com_Memcpy(s_videoCaptureBgra, bgra, n);
    s_videoCaptureWidth = width;
    s_videoCaptureHeight = height;
    s_videoCaptureHasFrame = 1;
    s_videoCaptureReady = 1;
}

/* Called by the engine's CL_TakeVideoFrame path (cl_avi.c) once per
 * recorded frame. `w`×`h` is the AVI stream dimension (from r_custom*
 * or glconfig). captureBuffer receives tightly-packed RGB (no row
 * padding, no alpha). If readback is late, we fall back to the most
 * recently stored frame instead of zeroing the capture buffer. */
static void RE_TakeVideoFrame(int w, int h, byte *captureBuffer,
                              byte *encodeBuffer, qboolean motionJpeg) {
    size_t rgbSize;

    if (captureBuffer == NULL || w <= 0 || h <= 0) {
        return;
    }

    rgbSize = (size_t)w * (size_t)h * 3;

    if (s_videoCaptureWidth <= 0 || s_videoCaptureHeight <= 0 ||
        !s_videoCaptureHasFrame || s_videoCaptureBgra == NULL) {
        Com_Memset(captureBuffer, 0, rgbSize);
        return;
    }

    if (!s_videoCaptureReady) {
        s_videoCaptureMissedFrames++;
        if (s_videoCaptureMissedFrames <= 5 && ri.Printf) {
            ri.Printf(PRINT_DEVELOPER,
                      "[video-capture] readback miss/frame lag (%dx%d -> %dx%d), reusing buffered frame\n",
                      s_videoCaptureWidth, s_videoCaptureHeight, w, h);
        }
    }

    RE_ConvertVideoFrame(s_videoCaptureBgra, s_videoCaptureWidth,
                        s_videoCaptureHeight, w, h, captureBuffer);
    s_videoCaptureReady = 0;
    s_videoCaptureHasFrame = 1;

    if (ri.Printf && s_videoCaptureMissedFrames > 0 && s_videoCaptureMissedFrames <= 5) {
        ri.Printf(PRINT_DEVELOPER,
                  "[video-capture] wrote buffered frame after %llu missed readback(s)\n",
                  (unsigned long long)s_videoCaptureMissedFrames);
    }

    /* Upstream GL renderer uses a two-phase approach: RE_TakeVideoFrame
     * schedules, RB_TakeVideoFrameCmd writes. Our stub has no backend
     * phase — do the write synchronously. For motionJpeg we'd call
     * CL_SaveJPGToBuffer first; for raw we can pass captureBuffer
     * straight through. AVI muxer is happy with raw 24-bit RGB (BI_RGB
     * biCompression when motionJpeg=false). */
    if (ri.CL_WriteAVIVideoFrame) {
        if (motionJpeg && ri.CL_SaveJPGToBuffer && encodeBuffer) {
            size_t jpgSize = ri.CL_SaveJPGToBuffer(encodeBuffer, rgbSize,
                /* quality */ 90, w, h, captureBuffer, /* padding */ 0);
            ri.CL_WriteAVIVideoFrame(encodeBuffer, (int)jpgSize);
        } else {
            ri.CL_WriteAVIVideoFrame(captureBuffer, (int)rgbSize);
        }
    }
}
static void RE_ThrottleBackend(void) {}
static void RE_FinishBloom(void) {}
static void R_SetColorMappings(void) {}
static qboolean RE_CanMinimize(void) { return qfalse; }
static const glconfig_t *RE_GetConfig(void) { return &s_glConfig; }
static void RE_VertexLighting(qboolean allowed) {}
static void RE_SyncRender(void) {}

void Q3MetalRenderer_UpdateDrawableSize(int width, int height) {
    if (width <= 0 || height <= 0) {
        return;
    }

    s_glConfig.vidWidth = width;
    s_glConfig.vidHeight = height;
    s_glConfig.windowAspect = (float)width / (float)height;
    s_frameSnapshot.drawableWidth = (uint32_t)width;
    s_frameSnapshot.drawableHeight = (uint32_t)height;
    /* Re-sync the client-side capture size each time the drawable
     * moves. Matters specifically for the `video` command pipeline
     * (cl_avi.c) which snapshots cls.captureWidth at AVI-open time. */
    if (ri.CL_SetScaling) {
        ri.CL_SetScaling(1.0f, width, height);
    }
}

/* Keep capture dimensions on the same coordinate path as what we
 * actually hand to Q3MetalRenderer_StoreVideoFrame at render-time.
 * This is intentionally distinct from render size updates above so
 * upscaling paths can render at a smaller offscreen size but still
 * capture the final displayed frames at output size. */
void Q3MetalRenderer_UpdateCaptureSize(int width, int height) {
    if (width <= 0 || height <= 0) {
        return;
    }
    if (ri.CL_SetScaling) {
        ri.CL_SetScaling(1.0f, width, height);
    }
}

const Q3MetalFrameSnapshot *Q3MetalRenderer_GetFrameSnapshot(void) {
    return &s_frameSnapshot;
}

const Q3MetalVertex *Q3MetalRenderer_GetVertices(void) {
    return s_vertices;
}

const Q3MetalDrawCmd *Q3MetalRenderer_GetDrawCommands(void) {
    return s_draws;
}

const Q3MetalWorldVertex *Q3MetalRenderer_GetWorldVertices(void) {
    return s_world.vertices;
}

const uint32_t *Q3MetalRenderer_GetWorldIndices(void) {
    return s_world.indices;
}

uint32_t Q3MetalRenderer_GetWorldVertexCount(void) {
    return s_world.vertexCount;
}

uint32_t Q3MetalRenderer_GetWorldIndexCount(void) {
    return s_world.indexCount;
}

int Q3MetalRenderer_IsWorldLoaded(void) {
    return s_world.loaded ? 1 : 0;
}

const Q3MetalWorldDrawCmd *Q3MetalRenderer_GetWorldDrawCommands(void) {
    if (s_world.visibleDrawsValid && s_world.visibleDraws != NULL) {
        return s_world.visibleDraws;
    }
    return s_world.draws;
}

uint32_t Q3MetalRenderer_GetWorldDrawCommandCount(void) {
    return MetalWorldCurrentDrawCount();
}

const Q3MetalWorldDrawCmd *Q3MetalRenderer_GetWorldAllDrawCommands(void) {
    return s_world.draws;
}

uint32_t Q3MetalRenderer_GetWorldAllDrawCommandCount(void) {
    return s_world.drawCount;
}

int Q3MetalRenderer_GetWorldFogCount(void) {
    return s_worldFogCount;
}

const Q3MetalWorldFog *Q3MetalRenderer_GetWorldFogs(void) {
    return s_worldFogsPublic;
}

int Q3MetalRenderer_GetFlareCount(void) { return s_worldFlareCount; }
const Q3MetalFlare *Q3MetalRenderer_GetFlares(void) { return s_worldFlares; }
uint32_t Q3MetalRenderer_GetFlareTextureHandle(void) { return s_flareTextureHandle; }

const Q3MetalEntityVertex *Q3MetalRenderer_GetEntityVertices(void) {
    return s_entityVertices;
}

const uint32_t *Q3MetalRenderer_GetEntityIndices(void) {
    return s_entityIndices;
}

const Q3MetalEntityDrawCmd *Q3MetalRenderer_GetEntityDrawCommands(void) {
    return s_entityDraws;
}

const Q3MetalSceneView *Q3MetalRenderer_GetSceneView(void) {
    return &s_sceneView;
}

/* Portal plane resolution, after ioq3 R_GetPortalOrientations: the plane
 * comes from the portal-marked surface's own triangles, and the
 * RT_PORTALSURFACE entity only selects which surface (stock accepts
 * |plane distance| <= 64). The refEntity axis is cgame's ByteToDir/angle
 * data, not the surface normal, so it is never used for the plane. */
#define METAL_PORTAL_MAX_ENTITY_DIST 64.0
#define METAL_PORTAL_PLANAR_EPSILON  1.0
#define METAL_PORTAL_MIN_TRI_CROSS   1.0e-3

/* Plane (normal . p = dist) and AABB of one portal draw's indexed triangles.
 * Normal is taken from the largest triangle (stock PlaneFromPoints winding:
 * (c-a) x (b-a)); every vertex must lie on it or the draw is rejected. */
static qboolean MetalPortal_PlaneForDraw(const Q3MetalWorldDrawCmd *draw,
                                         double outNormal[3], double *outDist,
                                         double outMins[3], double outMaxs[3]) {
    const uint32_t *indices = s_world.indices;
    const Q3MetalWorldVertex *verts = s_world.vertices;
    uint32_t first, count, t;
    int k;
    double bestLen = 0.0;
    double n[3] = { 0.0, 0.0, 0.0 };
    double p0[3] = { 0.0, 0.0, 0.0 };
    double dist;

    if (draw->indexCount < 3 || draw->firstIndex > s_world.indexCount ||
        draw->indexCount > s_world.indexCount - draw->firstIndex) {
        return qfalse;
    }
    first = draw->firstIndex;
    count = draw->indexCount - (draw->indexCount % 3u);
    for (k = 0; k < 3; ++k) {
        outMins[k] = 1.0e30;
        outMaxs[k] = -1.0e30;
    }

    for (t = 0; t < count; t += 3) {
        double v[3][3], d1[3], d2[3], c[3], len;
        int vi;
        for (vi = 0; vi < 3; ++vi) {
            uint32_t idx = indices[first + t + (uint32_t)vi];
            if (idx >= s_world.vertexCount) {
                return qfalse;
            }
            for (k = 0; k < 3; ++k) {
                float f = verts[idx].position[k];
                if (!isfinite(f)) {
                    return qfalse;
                }
                v[vi][k] = (double)f;
                if (v[vi][k] < outMins[k]) outMins[k] = v[vi][k];
                if (v[vi][k] > outMaxs[k]) outMaxs[k] = v[vi][k];
            }
        }
        for (k = 0; k < 3; ++k) {
            d1[k] = v[1][k] - v[0][k];
            d2[k] = v[2][k] - v[0][k];
        }
        c[0] = d2[1] * d1[2] - d2[2] * d1[1];
        c[1] = d2[2] * d1[0] - d2[0] * d1[2];
        c[2] = d2[0] * d1[1] - d2[1] * d1[0];
        len = sqrt(c[0] * c[0] + c[1] * c[1] + c[2] * c[2]);
        if (isfinite(len) && len > bestLen) {
            bestLen = len;
            for (k = 0; k < 3; ++k) {
                n[k] = c[k] / len;
                p0[k] = v[0][k];
            }
        }
    }
    if (bestLen < METAL_PORTAL_MIN_TRI_CROSS) {
        return qfalse;
    }
    dist = n[0] * p0[0] + n[1] * p0[1] + n[2] * p0[2];
    if (!isfinite(dist)) {
        return qfalse;
    }

    /* Indices were bounds-checked above. */
    for (t = 0; t < count; ++t) {
        const float *p = verts[indices[first + t]].position;
        double d = n[0] * p[0] + n[1] * p[1] + n[2] * p[2] - dist;
        if (fabs(d) > METAL_PORTAL_PLANAR_EPSILON) {
            return qfalse;
        }
    }

    for (k = 0; k < 3; ++k) {
        outNormal[k] = n[k];
    }
    *outDist = dist;
    return qtrue;
}

/* Returns 1=mirror, 2=remote portal; two origin+axis[3] arrays (12 floats).
 * Camera orientation follows renderer/tr_main.c R_GetPortalOrientations. */
int Q3MetalRenderer_GetPortalView(float *surface12, float *camera12,
                                 uint32_t *firstIndex) {
    const refEntity_t *bestEntity = NULL;
    double bestScore = 1.0e30, bestNormal[3], bestDist = 0;
    if (!surface12 || !camera12 || !firstIndex || !s_world.loaded ||
        !s_world.visibleDrawsValid || !s_framePortalSurfaceCount) return 0;
    for (uint32_t di = 0; di < s_world.visibleDrawCount; ++di) {
        const Q3MetalWorldDrawCmd *draw = &s_world.visibleDraws[di];
        double n[3], dist, mins[3], maxs[3];
        if (!(draw->flags & Q3_METAL_WORLD_DRAWFLAG_PORTAL) ||
            !MetalPortal_PlaneForDraw(draw, n, &dist, mins, maxs)) continue;
        for (int ei = 0; ei < s_framePortalSurfaceCount; ++ei) {
            const refEntity_t *e = &s_framePortalSurfaces[ei];
            double d = 0, boxDist = 0, viewDist = 0, forward = 0;
            for (int k = 0; k < 3; ++k) {
                d += n[k] * e->origin[k];
                double outside = e->origin[k] < mins[k] ? mins[k] - e->origin[k] :
                    (e->origin[k] > maxs[k] ? e->origin[k] - maxs[k] : 0);
                boxDist += outside * outside;
                double delta = (mins[k] + maxs[k]) * .5 - s_sceneView.viewOrigin[k];
                viewDist += delta * delta;
                forward += delta * s_sceneView.viewAxis[k];
            }
            d -= dist;
            if (!isfinite(d) || fabs(d) > METAL_PORTAL_MAX_ENTITY_DIST ||
                boxDist > METAL_PORTAL_MAX_ENTITY_DIST * METAL_PORTAL_MAX_ENTITY_DIST ||
                forward <= 0) continue;
            /* One remote view per frame, like the existing portal budget. */
            if (viewDist >= bestScore) continue;
            bestScore = viewDist; bestEntity = e; *firstIndex = draw->firstIndex;
            bestDist = d < 0 ? -dist : dist;
            for (int k = 0; k < 3; ++k) bestNormal[k] = d < 0 ? -n[k] : n[k];
        }
    }
    if (!bestEntity) return 0;
    vec3_t origin, axis[3], cameraOrigin, cameraAxis[3];
    for (int k = 0; k < 3; ++k) axis[0][k] = (float)bestNormal[k];
    PerpendicularVector(axis[1], axis[0]);
    CrossProduct(axis[0], axis[1], axis[2]);
    float distance = DotProduct(bestEntity->origin, axis[0]) - (float)bestDist;
    VectorMA(bestEntity->origin, -distance, axis[0], origin);
    qboolean mirror = VectorCompare(bestEntity->origin, bestEntity->oldorigin);
    if (mirror) {
        VectorCopy(origin, cameraOrigin);
        VectorNegate(axis[0], cameraAxis[0]);
        VectorCopy(axis[1], cameraAxis[1]);
        VectorCopy(axis[2], cameraAxis[2]);
    } else {
        VectorCopy(bestEntity->oldorigin, cameraOrigin);
        VectorNegate(bestEntity->axis[0], cameraAxis[0]);
        VectorNegate(bestEntity->axis[1], cameraAxis[1]);
        VectorCopy(bestEntity->axis[2], cameraAxis[2]);
        float roll = bestEntity->skinNum;
        if (bestEntity->oldframe) {
            roll = bestEntity->frame ? s_frameSnapshot.shaderTime * bestEntity->frame :
                roll + sinf(s_frameSnapshot.shaderTime * 3.0f) * 4.0f;
        }
        if (roll != 0) {
            vec3_t side; VectorCopy(cameraAxis[1], side);
            RotatePointAroundVector(cameraAxis[1], cameraAxis[0], side, roll);
            CrossProduct(cameraAxis[0], cameraAxis[1], cameraAxis[2]);
        }
    }
    for (int k = 0; k < 3; ++k) {
        if (!isfinite(origin[k]) || !isfinite(cameraOrigin[k])) return 0;
        for (int a = 0; a < 3; ++a)
            if (!isfinite(axis[a][k]) || !isfinite(cameraAxis[a][k])) return 0;
    }
    for (int k = 0; k < 3; ++k) {
        surface12[k] = origin[k]; camera12[k] = cameraOrigin[k];
        for (int a = 0; a < 3; ++a) {
            surface12[3 + a * 3 + k] = axis[a][k];
            camera12[3 + a * 3 + k] = cameraAxis[a][k];
        }
    }
    return mirror ? 1 : 2;
}

int Q3MetalRenderer_GetPortalSurface(float *outOrigin3, float *outAxis9) {
    float surface[12], camera[12]; uint32_t first;
    if (!outOrigin3 || !outAxis9 || !Q3MetalRenderer_GetPortalView(surface, camera, &first)) return 0;
    Com_Memcpy(outOrigin3, surface, 3 * sizeof(float));
    Com_Memcpy(outAxis9, surface + 3, 9 * sizeof(float));
    return 1;
}

int Q3MetalRenderer_GetTextureInfo(uint32_t textureHandle, Q3MetalTextureInfo *outInfo) {
    metalTexture_t *texture = FindTextureByHandle((qhandle_t)textureHandle);
    if (texture == NULL || outInfo == NULL || texture->rgbaBytes == NULL) {
        return 0;
    }

    outInfo->handle = texture->handle;
    outInfo->width = (uint32_t)texture->width;
    outInfo->height = (uint32_t)texture->height;
    outInfo->generation = texture->generation;
    outInfo->rgbaBytes = texture->rgbaBytes;
    outInfo->flags = texture->isLightmap ? Q3_METAL_TEXTURE_FLAG_LIGHTMAP : 0u;
    outInfo->tcModCount = (uint32_t)texture->tcModCount;
    {
        int i;
        for (i = 0; i < Q3_MAX_TCMODS; ++i) {
            outInfo->tcMods[i] = texture->tcMods[i];
        }
    }
    outInfo->alphaFunc = (uint32_t)texture->alphaFunc;
    outInfo->rgbGen = (uint32_t)texture->rgbGen;
    outInfo->alphaGen = (uint32_t)texture->alphaGen;
    outInfo->rgbWaveFunc  = (uint32_t)texture->rgbWaveFunc;
    outInfo->rgbWaveBase  = texture->rgbWaveBase;
    outInfo->rgbWaveAmp   = texture->rgbWaveAmp;
    outInfo->rgbWavePhase = texture->rgbWavePhase;
    outInfo->rgbWaveFreq  = texture->rgbWaveFreq;
    outInfo->alphaWaveFunc  = (uint32_t)texture->alphaWaveFunc;
    outInfo->alphaWaveBase  = texture->alphaWaveBase;
    outInfo->alphaWaveAmp   = texture->alphaWaveAmp;
    outInfo->alphaWavePhase = texture->alphaWavePhase;
    outInfo->alphaWaveFreq  = texture->alphaWaveFreq;
    outInfo->rgbConstColor[0] = texture->rgbConstColor[0];
    outInfo->rgbConstColor[1] = texture->rgbConstColor[1];
    outInfo->rgbConstColor[2] = texture->rgbConstColor[2];
    outInfo->alphaConst = texture->alphaConst;
    outInfo->deformWaveFunc  = (uint32_t)texture->deformWaveFunc;
    outInfo->deformWaveDiv   = texture->deformWaveDiv;
    outInfo->deformWaveBase  = texture->deformWaveBase;
    outInfo->deformWaveAmp   = texture->deformWaveAmp;
    outInfo->deformWavePhase = texture->deformWavePhase;
    outInfo->deformWaveFreq  = texture->deformWaveFreq;
    return 1;
}

const char *Q3MetalRenderer_GetTextureName(uint32_t textureHandle) {
    metalTexture_t *texture = FindTextureByHandle((qhandle_t)textureHandle);
    if (texture == NULL) {
        return NULL;
    }
    return texture->name;
}

/* Final-image postprocess tone curve — port of Q2's MetalPostprocess.
 *
 * Compute kernel applied in-place on the drawable after all renderer
 * encoders complete and before commandBuffer.present(). Two ops, in order:
 *     rgb = saturate(rgb * intensity);
 *     rgb = pow(rgb, gamma);
 *
 * Default fixed intensity was tuned to match Catalyst+RT lighting at medium
 * upscale. Auto-exposure now replaces that multiplier when enabled; the fixed
 * r_postprocess_intensity remains the exact legacy fallback and initial value.
 *
 * These accessors are idempotent: ri.Cvar_Get registers on first
 * call, returns the existing cvar on subsequent calls. Range clamps are
 * defensive — keeps a user dialing extreme values from blowing out or
 * crushing the image entirely.
 *
 * NULL-guard for early call: Swift `drawFrame` can fire during the
 * `[Q3-BOOT] yielding 200ms for LoadingOverlay paint` window, BEFORE
 * GetRefAPI populates the static `ri` refimport_t (file-scope zero-init
 * until GetRefAPI runs). Calling `ri.Cvar_Get` then dereferences a NULL
 * function pointer → EXC_BAD_ACCESS at address 0x0. Returning the
 * cvar-default value when `ri.Cvar_Get == NULL` lets the postprocess
 * pipeline lazy-init harmlessly on the first real frame; once GetRefAPI
 * runs, subsequent calls register the cvar and read its live value. */
int Q3_PostprocessEnabled(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_postprocess", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 1;
}

/* Swift bridge for PBR material paths. Backs onto the
 * metalTexture_t.pbrMaterial pointer the texture register hook
 * stamped at load time. Returns a static-storage Q3PBRMaterialPaths
 * mirror per query — Swift treats the pointer as immutable for the
 * duration of the call site. */
const Q3PBRMaterialPaths *Q3MetalRenderer_GetPBRMaterial(unsigned int textureHandle) {
    static Q3PBRMaterialPaths s_paths;  /* not thread-safe; Swift renderer is single-threaded */
    if (!q3_pbr_enabled()) return NULL;
    if (textureHandle == 0) return NULL;
    metalTexture_t *tex = FindTextureByHandle((qhandle_t)textureHandle);
    if (tex == NULL) return NULL;
    const q3_pbr_material_t *m = (const q3_pbr_material_t *)tex->pbrMaterial;
    if (Q3PBRMaterialIsMissSentinel(m)) return NULL;
    /* Composite-handle fallback. Entity per-stage handles register with
     * composite names like "*entity-stage:N:models/.../plasammo.tga"
     * (created at line 2198) and do NOT bind a pbrMaterial at registration.
     * Without this fallback, the Swift PBR getters (pbrAlbedoTexture,
     * pbrNormalTexture, etc.) early-bail and the authored RTX Remix maps
     * (e.g. plasammo hash 18180F4164BB190D albedo + 426C8DBA4F14F12C normal
     * + height) never load — even though they're in materials_by_name. Re-
     * resolve via the name table by stripping the "*entity-stage:N:" prefix
     * so authored materials reach the entity draw path. */
    if ((m == NULL || !PBRTextureMaterialUsable(tex, m)) && tex->name[0] != '\0') {
        const char *resolve = tex->name;
        if (resolve[0] == '*') {
            const char *firstColon = strchr(resolve + 1, ':');
            if (firstColon) {
                const char *secondColon = strchr(firstColon + 1, ':');
                if (secondColon && secondColon[1]) resolve = secondColon + 1;
            }
        }
        {
            const q3_pbr_material_t *mn = q3_pbr_lookup_by_name(resolve);
            if (mn != NULL) {
                m = mn;
                tex->pbrMaterial = mn;
            } else if (m == NULL && q3_pbr_table_ready()) {
                tex->pbrMaterial = Q3_PBR_MATERIAL_MISS_SENTINEL;
            }
        }
    } else if (m == NULL && q3_pbr_table_ready()) {
        tex->pbrMaterial = Q3_PBR_MATERIAL_MISS_SENTINEL;
    }
    if (m == NULL) return NULL;
    s_paths.albedo    = m->albedo;
    s_paths.normal    = m->normal;
    s_paths.roughness = m->roughness;
    s_paths.metallic  = m->metallic;
    s_paths.emissive  = m->emissive;
    s_paths.height    = m->height;
    s_paths.emissive_intensity = m->emissive_intensity;
    s_paths.emissive_color_r   = m->emissive_color_r;
    s_paths.emissive_color_g   = m->emissive_color_g;
    s_paths.emissive_color_b   = m->emissive_color_b;
    s_paths.has_emissive_color = m->has_emissive_color;
    s_paths.roughness_constant = m->roughness_constant;
    s_paths.metallic_constant = m->metallic_constant;
    s_paths.sprite_cols = m->sprite_cols;
    s_paths.sprite_rows = m->sprite_rows;
    s_paths.sprite_fps  = m->sprite_fps;
    s_paths.displace_in = m->displace_in;
    s_paths.displace_out = m->displace_out;
    return &s_paths;
}

/* Name-based PBR material lookup for indirect-name cases (entity envmap
 * stages bound under the shader name like models/powerups/health/yellow
 * but whose atlas metadata is keyed in materials.json by the underlying
 * envmap source path like textures/effects/envmapyel). Mirrors the
 * handle-based getter; consumers use this when the handle lookup yields
 * no sprite_sheet data. */
const Q3PBRMaterialPaths *Q3MetalRenderer_GetPBRMaterialByName(const char *name) {
    static Q3PBRMaterialPaths s_paths;
    if (!q3_pbr_enabled()) return NULL;
    if (name == NULL || name[0] == '\0') return NULL;
    const q3_pbr_material_t *m = q3_pbr_lookup_by_name(name);
    if (m == NULL) return NULL;
    s_paths.albedo    = m->albedo;
    s_paths.normal    = m->normal;
    s_paths.roughness = m->roughness;
    s_paths.metallic  = m->metallic;
    s_paths.emissive  = m->emissive;
    s_paths.height    = m->height;
    s_paths.emissive_intensity = m->emissive_intensity;
    s_paths.emissive_color_r   = m->emissive_color_r;
    s_paths.emissive_color_g   = m->emissive_color_g;
    s_paths.emissive_color_b   = m->emissive_color_b;
    s_paths.has_emissive_color = m->has_emissive_color;
    s_paths.roughness_constant = m->roughness_constant;
    s_paths.metallic_constant = m->metallic_constant;
    s_paths.sprite_cols = m->sprite_cols;
    s_paths.sprite_rows = m->sprite_rows;
    s_paths.sprite_fps  = m->sprite_fps;
    s_paths.displace_in = m->displace_in;
    s_paths.displace_out = m->displace_out;
    return &s_paths;
}

/* PBR materials cvar accessor — referenced by code/ios/q3_pbr.c.
 * Default OFF until the asset pipeline + DDS decoder are wired up;
 * shipping it default-on with no replacement DDS files in the bundle
 * would just degrade to "no-op + extra hashing CPU per texture load". */
int q3_pbr_cvar_enabled(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Default ON now that the bundle-path fallback ships the curated
     * subset under <bundle>/baseq3/pbr/ — no env vars required. */
    cvar_t *cv = ri.Cvar_Get("r_pbrMaterials", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 0;
}

static int Q3_DefaultPBRTextureBudgetMB(void) {
    static int s_defaultBudgetMB = -1;
    if (s_defaultBudgetMB >= 0) {
        return s_defaultBudgetMB;
    }

    unsigned long long memoryBytes = 0;
#if defined(__APPLE__)
#if TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST
    size_t available = os_proc_available_memory();
    if (available > 0) {
        memoryBytes = (unsigned long long)available;
    }
#endif
    if (memoryBytes == 0) {
        uint64_t physical = 0;
        size_t physicalSize = sizeof(physical);
        if (sysctlbyname("hw.memsize", &physical, &physicalSize, NULL, 0) == 0 && physical > 0) {
            memoryBytes = (unsigned long long)physical;
        }
    }
#endif

    if (memoryBytes == 0) {
        s_defaultBudgetMB = 4096;
        return s_defaultBudgetMB;
    }

    unsigned long long memoryMB = memoryBytes / (1024ull * 1024ull);
    unsigned long long halfMB = memoryMB / 2ull;
    if (halfMB == 0) {
        halfMB = memoryMB;
    }
    if (halfMB > 4096ull) {
        halfMB = 4096ull;
    }
    s_defaultBudgetMB = (int)halfMB;
    return s_defaultBudgetMB;
}

int Q3_PBRTextureBudgetMB(void) {
    int defaultBudgetMB = Q3_DefaultPBRTextureBudgetMB();
    if (ri.Cvar_Get == NULL) {
        return defaultBudgetMB;
    }
    char defaultValue[32];
    snprintf(defaultValue, sizeof(defaultValue), "%d", defaultBudgetMB);
    cvar_t *cv = ri.Cvar_Get("r_pbr_texture_budget_mb", defaultValue, CVAR_ARCHIVE);
    int v = cv ? cv->integer : defaultBudgetMB;
    if (v < 0) v = 0;          /* 0 = unlimited / legacy */
    if (v > 65536) v = 65536;  /* guard absurd archived values */
    return v;
}

float Q3_PostprocessIntensity(void) {
    if (ri.Cvar_Get == NULL) return 2.2f;
    /* T3 exposure parity: default raised 1.5 -> 2.2 now that q3_postprocess
     * applies an ACES filmic roll-off (r_postprocess_tonemap) instead of a hard
     * saturate clip, so the extra pre-exposure lifts q3dm1 mid-tones toward the
     * RTX reference without blowing lit walls to flat white. Ceiling raised to
     * 4.0 for further live tuning. NOTE: CVAR_ARCHIVE — a device that persisted
     * an older value in q3config.cfg keeps that value; reset with
     * `r_postprocess_intensity 2.2` (or `seta`) to pick up the new default. */
    cvar_t *cv = ri.Cvar_Get("r_postprocess_intensity", "2.2", CVAR_ARCHIVE);
    float v = cv ? cv->value : 2.2f;
    if (v < 0.5f) v = 0.5f;
    if (v > 4.0f) v = 4.0f;
    return v;
}

/* r_postprocess_autoexposure (default 1): when enabled, Swift measures the
 * 3D scene's log-average luminance on the GPU and uses the adapted exposure
 * instead of the fixed r_postprocess_intensity multiplier. 0 preserves the
 * exact legacy fixed-intensity path for A/B captures. */
int Q3_PostprocessAutoExposure(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_postprocess_autoexposure", "1", CVAR_ARCHIVE);
    return (cv && cv->value != 0.0f) ? 1 : 0;
}

float Q3_ExposureMin(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    cvar_t *cv = ri.Cvar_Get("r_exposure_min", "0.5", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.05f) v = 0.05f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

float Q3_ExposureMax(void) {
    static qboolean migrationChecked = qfalse;
    if (ri.Cvar_Get == NULL) return 1.6f;
    /* Stage53: post-Stage52 RT scenes no longer need the old 2.4 ceiling.
     * q3dm0 RT normal-post opened to ~2.4 and blew out (luma 175 vs
     * raster 106 on Catalyst; 140 vs 77 on iPhone). A 1.6 ceiling matched
     * the raster counterpart on both platforms while leaving the measured
     * control set below the ceiling. */
    cvar_t *cv = ri.Cvar_Get("r_exposure_max", "1.6", CVAR_ARCHIVE);
    if (!migrationChecked) {
        migrationChecked = qtrue;
        if (cv && cv->value > 2.399f && cv->value < 2.401f &&
            cv->resetString && !Q_stricmp(cv->resetString, "1.6")) {
            if (ri.Cvar_Set != NULL) {
                ri.Cvar_Set("r_exposure_max", "1.6");
            }
            return 1.6f;
        }
    }
    float v = cv ? cv->value : 1.6f;
    if (v < 0.05f) v = 0.05f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

/* r_exposure_highlight_limit (default 0.9): when auto exposure is enabled,
 * Swift also meters a full-frame P95-ish highlight proxy and caps exposure so
 * that bright ceilings/skies land at or below this pre-ACES level. 0 disables
 * the guard and preserves Stage32 mean-log-luminance behavior. */
float Q3_ExposureHighlightLimit(void) {
    if (ri.Cvar_Get == NULL) return 0.9f;
    cvar_t *cv = ri.Cvar_Get("r_exposure_highlight_limit", "0.9", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.9f;
    if (v < 0.0f) v = 0.0f;
    if (v > 4.0f) v = 4.0f;
    return v;
}

/* r_postprocess_tonemap (default 1 = ON): when set, q3_postprocess applies an
 * ACES filmic tonemap after pre-exposure so raised exposure rolls highlights
 * off smoothly instead of hard-clipping. 0 = legacy hard saturate clip. */
int Q3_PostprocessTonemap(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_postprocess_tonemap", "1", CVAR_ARCHIVE);
    return (cv && cv->value != 0.0f) ? 1 : 0;
}

float Q3_PostprocessGamma(void) {
    if (ri.Cvar_Get == NULL) return 0.95f;
    cvar_t *cv = ri.Cvar_Get("r_postprocess_gamma", "0.95", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.95f;
    if (v < 0.5f) v = 0.5f;
    if (v > 2.5f) v = 2.5f;
    return v;
}

/* PBR Phase 4 runtime tunables. Defaults match the hardcoded values from
 * b2b6f0c v6. Range-clamped so a misconfigured value can't blow out the
 * highlight or make it invisible. */
float Q3_PBRRimIntensity(void) {
    if (ri.Cvar_Get == NULL) return 0.55f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_rim_intensity", "0.55", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.55f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.5f) v = 1.5f;
    return v;
}

float Q3_PBRRimFalloff(void) {
    if (ri.Cvar_Get == NULL) return 2.5f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_rim_falloff", "2.5", CVAR_ARCHIVE);
    float v = cv ? cv->value : 2.5f;
    if (v < 1.0f) v = 1.0f;
    if (v > 5.0f) v = 5.0f;
    return v;
}

/* PBR Phase 6 IBL gate. Default "1" — the procedural sky-gradient cubemap
 * is built once at first entity draw and shared across all weapon viewmodel
 * draws. Set "0" to A/B against Phase 5 (flat 0.35 ambient floor). */
int Q3_PBRIBLEnabled(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_pbr_ibl", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 1;
}

/* PBR Phase 5 gate. Default "1" — enables the Cook-Torrance + Burley
 * direct-sun lighting block inside the hasFullPBR branch. Set "0" to A/B
 * against Phase 4 v6 (Fresnel rim only, no GGX peak). Used for the user's
 * "decide if Phase 5 should remain default" comparison. */
int Q3_PBRPhase5Enabled(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_pbr_phase5", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 1;
}

/* PBR Phase 8 — world-surface PBR shading.
 *
 * Augments the existing Phase 3 Mikkelsen normal-map block in
 * q3_world_fragment with a Cook-Torrance + IBL composition. Synthetic
 * defaults (0.55 roughness / 0.50 metallic) for all world surfaces —
 * Q3 stock textures don't ship authored rough/metal, and the RTX Remix
 * mod's 2,804 hex-hashed DDS pool is unreachable until the hash algo
 * is cracked. Visible effect: walls show IBL chrome cue, soft sky-cube
 * reflection on metal-leaning surfaces, brighter shadow side (no GI
 * compensation).
 *
 *   r_pbr_world_textures      gate, default "1"
 *   r_pbr_world_ambient_boost [0..1.5] additive diffuse-IBL fraction,
 *                             default "0.42" — light shadow-side fill.
 *                             Tune upward at runtime via console if RT
 *                             scenes still read too dark; common bump:
 *                             `r_pbr_world_ambient_boost 0.6`.
 *   r_pbr_world_spec_boost    [0..2] specular IBL highlight intensity,
 *                             default "1.05" — chrome cue strength.
 *                             Tune via `r_pbr_world_spec_boost <v>` if
 *                             highlights become too hot post-neutral-cube. */
int   Q3_PBRWorldEnabled(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_pbr_world_textures", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 1;
}
float Q3_PBRWorldAmbientBoost(void) {
    if (ri.Cvar_Get == NULL) return 0.42f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_world_ambient_boost", "0.42", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.42f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.5f) v = 1.5f;
    return v;
}
float Q3_PBRWorldSpecBoost(void) {
    if (ri.Cvar_Get == NULL) return 1.05f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_world_spec_boost", "1.05", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.05f;
    if (v < 0.0f) v = 0.0f;
    if (v > 2.0f) v = 2.0f;
    return v;
}
/* r_pbr_viewmodel_floor (default 0) — viewmodel-only PBR base-color
 * floor. Most weapon viewmodels are authored metallic=1.0; with our
 * neutral 0.08 procedural envCube an IBL-only metal surface comes out
 * near-black regardless of orientation. The floor clamps `base.rgb` to
 * `max(base.rgb, texel.rgb * floor)` ONLY for RF_DEPTHHACK draws in
 * `q3_entity_fragment`. World, entity-pickup, and HUD paths are unchanged.
 * 0.0 = off (pure PBR look). 0.35/0.50/0.65 are the suggested test sweep.
 * Range-clamped 0..1 to avoid blown-out viewmodels at silly values. */
/* r_pbr_envcube_grey (default 0.08, CVAR_ARCHIVE, clamped 0..1) — the
 * uniform linear grey value used to fill every face of the procedural
 * fallback envCube in `ensurePBREnvCube()`. Defaults match indoor /
 * dungeon maps; tune at runtime per scene mood:
 *   r_pbr_envcube_grey 0.02   - space / void (q3dm17 family)
 *   r_pbr_envcube_grey 0.08   - default (q3dm6 / q3dm10 / q3dm11 / indoor)
 *   r_pbr_envcube_grey 0.15   - brighter outdoor fill
 *   r_pbr_envcube_grey 0      - pure black (extreme test)
 * Swift caches the value used for the last-built procedural cube and
 * invalidates when the cvar moves, so a console set takes effect on
 * the next draw without an app relaunch. */
/* Production effective minimum for the procedural envCube grey. Below
 * this value, full-metal world entities (chrome pickups, dropped
 * weapons) render pure-black because their IBL specular sample IS the
 * cube — viewmodel weapons are saved by `r_pbr_viewmodel_floor` but
 * non-RF_DEPTHHACK entities have no equivalent floor and crater visibly.
 * Sweep across {0.50, 0.12, 0.08, 0.02, 0.00} showed the artifact
 * appears reliably below ~0.04. Keep the raw cvar tunable for tooling
 * but clamp the effective value to this minimum for normal gameplay. */
#define Q3_PBR_ENVCUBE_GREY_MIN 0.04f

/* Returns the cvar value verbatim (no production floor). Used by the
 * diagnostic log to surface requested-vs-effective in `[Q3-PBR-IBL]
 * procedural envCube ready ... requestedGrey=X effectiveGrey=Y`. */
float Q3_PBREnvCubeGreyRequested(void) {
    if (ri.Cvar_Get == NULL) return 0.08f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_envcube_grey", "0.08", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.08f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_PBREnvCubeGrey(void) {
    float requested = Q3_PBREnvCubeGreyRequested();
    if (ri.Cvar_Get == NULL) return requested;
    /* Debug-only bypass for capturing the true cvar value (e.g. taking
     * pure-PBR reference screenshots for the docs). When set != 0 the
     * production floor is skipped — DON'T leave this on for gameplay
     * unless you accept the black-pickup artifact. */
    cvar_t *dbg = ri.Cvar_Get("r_pbr_envcube_grey_debug", "0", CVAR_ARCHIVE);
    int bypassFloor = dbg ? dbg->integer : 0;
    if (bypassFloor) return requested;
    return (requested > Q3_PBR_ENVCUBE_GREY_MIN) ? requested : Q3_PBR_ENVCUBE_GREY_MIN;
}

int Q3_PBREnvCubeLive(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_pbr_envcube_live", "1", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

/* r_pbr_envcube_probe_radius (default 384) — live envcube probe draw-set
 * LOD radius in Q3 world units. The probe still uses the BSP PVS at the
 * camera origin and still renders sky; this radius only drops distant local
 * BSP surfaces that a 128px blurry IBL probe cannot resolve. 0 disables the
 * distance cap while keeping the PVS cut. */
float Q3_PBREnvCubeProbeRadius(void) {
    float v;
    if (ri.Cvar_Get == NULL) return 384.0f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_envcube_probe_radius", "384", CVAR_ARCHIVE);
    v = cv ? cv->value : 384.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 8192.0f) v = 8192.0f;
    return v;
}

/* r_pbr_emissive_intensity_max (default 3.0, CVAR_ARCHIVE, clamped
 * 0..16) — emissive intensity ceiling used by `emissiveParamsForPBRMaterial`
 * to cap `materials.json::emissive_intensity` values before they reach
 * the GPU. MSL gate adds `eSample * tint * intensity` to the per-pixel
 * colour; with the BGRA8 backbuffer the result clips to white above
 * ~1.0 luminance. Historical default of 4.0 was set when entity emissive
 * was silently broken (`emissiveParams` mutation happened post-encoder-
 * upload, so the GPU never saw it). Once the 2026-06-10 ordering fix
 * wired entity emissive correctly, the 4.0 ceiling exposed itself as
 * white blobs on chrome/envmap entities (quad shell, health/armor
 * pickups, viewmodel hot-bits). Catalyst q3dm17 sweeps on 2026-06-14
 * showed 3.0 restores the authored RTX Remix-style space-map emissive
 * punch while staying below the old all-white 4.0/8.0 look. */
float Q3_PBREmissiveIntensityMax(void) {
    if (ri.Cvar_Get == NULL) return 64.0f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_emissive_intensity_max", "64.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 3.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1024.0f) v = 1024.0f;
    return v;
}

float Q3_PBRViewmodelFloor(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_viewmodel_floor", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_PBREntityFloor(void) {
    if (ri.Cvar_Get == NULL) return 0.40f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_entity_floor", "0.40", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.40f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

/* r_world_debug_mode — runtime swap for what was a compile-time constant
 * (MetalView.swift Coordinator.worldDebugMode). Drives the world fragment
 * shader's debug-mode branch:
 *   0 = normal (default), 1 = base texture only, 2 = lightmap only,
 *   3 = UV1 visualization, 4 = vertex color only.
 * Not archived: this is a developer diag toggle; we don't want it sticking
 * across sessions if someone forgets it on. Clamped to [0..4]. */
int Q3_WorldDebugMode(void) {
    if (ri.Cvar_Get == NULL) return 0;
    cvar_t *cv = ri.Cvar_Get("r_world_debug_mode", "0", 0);
    int v = cv ? cv->integer : 0;
    if (v < 0) v = 0;
    if (v > 4) v = 4;
    return v;
}

int Q3_PBRWorldClassMatchEnabled(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_pbr_world_class_match", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 1;
}

int Q3_PBRBakedLightmaps(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Diagnostic parity toggle: when enabled, Swift suppresses Q3 tcMod
     * chains on world surfaces that have authored Remix/PBR materials,
     * approximating RTX Remix baked-lightmap/static-surface behavior.
     * Not archived: this is a test switch, not a user preference. */
    cvar_t *cv = ri.Cvar_Get("r_pbr_baked_lightmaps", "0", 0);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_PBRSunShadows(void) {
    if (ri.Cvar_Get == NULL) return 1;
    /* Raster-path DistantLight PCF shadow map. Not archived: test/tuning switch. */
    cvar_t *cv = ri.Cvar_Get("r_pbr_sun_shadows", "1", 0);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_PBROnlyTextures(void) {
    if (ri.Cvar_Get == NULL) return 1;
    /* Diagnostics: when enabled, Swift binds a visible placeholder instead
     * of falling back to the original pak0/classic texture on missing PBR. */
    cvar_t *cv = ri.Cvar_Get("r_pbr_only_textures", "1", CVAR_ARCHIVE);
    return cv ? cv->integer : 1;
}

int Q3_PortalRender(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_portal_render", "1", CVAR_ARCHIVE);
    return (cv && cv->integer == 0) ? 0 : 1;
}

float Q3_RTMix(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_mix", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_SetRTMix(float mix) {
    if (mix < 0.0f) mix = 0.0f;
    if (mix > 1.0f) mix = 1.0f;
    if (ri.Cvar_Get == NULL) return mix;
    ri.Cvar_Get("r_rt_mix", "0", CVAR_ARCHIVE);
    if (ri.Cvar_SetValue != NULL) {
        ri.Cvar_SetValue("r_rt_mix", mix);
    } else if (ri.Cvar_Set != NULL) {
        char buf[32];
        Com_sprintf(buf, sizeof(buf), "%g", mix);
        ri.Cvar_Set("r_rt_mix", buf);
    }
    return Q3_RTMix();
}

float Q3_RTExposure(void) {
    static qboolean migrationChecked = qfalse;
    if (ri.Cvar_Get == NULL) return 1.0f;
    /* Stage52: retire the legacy 0.65 RT pre-exposure. The pre-darken was
     * useful before RT/raster post-chain unification; after cce80966 it
     * just writes an artificially dark HDR buffer before the shared post
     * pass. Default 1.0 is neutral/correct, not a look-tuning boost. */
    cvar_t *cv = ri.Cvar_Get("r_rt_exposure", "1.0", CVAR_ARCHIVE);
    if (!migrationChecked) {
        migrationChecked = qtrue;
        if (cv && cv->value > 0.649f && cv->value < 0.651f &&
            cv->resetString && !Q_stricmp(cv->resetString, "1.0")) {
            if (ri.Cvar_Set != NULL) {
                ri.Cvar_Set("r_rt_exposure", "1.0");
            }
            return 1.0f;
        }
    }
    float v = cv ? cv->value : 1.0f;
    if (v < 0.05f) v = 0.05f;
    if (v > 4.0f) v = 4.0f;
    return v;
}

float Q3_RTGamma(void) {
    if (ri.Cvar_Get == NULL) return 1.15f;
    cvar_t *cv = ri.Cvar_Get("r_rt_gamma", "1.15", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.15f;
    if (v < 0.25f) v = 0.25f;
    if (v > 3.0f) v = 3.0f;
    return v;
}

float Q3_RTAmbient(void) {
    if (ri.Cvar_Get == NULL) return 0.08f;
    cvar_t *cv = ri.Cvar_Get("r_rt_ambient", "0.08", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.08f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTNormalMix(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    /* Stage47: this was a developer normal-visualization overlay with an
     * archived 0.06 default. On dark RT scenes (NV15/q3dm0) that 6% normal
     * color dominated the real albedo*lightmap term and produced the
     * magenta/green/blue orientation palette. Keep the cvar for explicit
     * debugging, but default/migrate it off; r_rt_debug_view 4 is the normal
     * diagnostic path now. */
    cvar_t *cv = ri.Cvar_Get("r_rt_normal_mix", "0", 0);
    if (cv && cv->value > 0.059f && cv->value < 0.061f &&
        cv->resetString && !Q_stricmp(cv->resetString, "0")) {
        if (ri.Cvar_Set != NULL) {
            ri.Cvar_Set("r_rt_normal_mix", "0");
        }
        return 0.0f;
    }
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

/* r_rt_normal_scale (default 0.0 = OFF) — RT PBR normal-map perturbation
 * strength (Step 2c). When > 0, rtKernel samples the per-material normal DDS
 * from the RTTexTable sidecar (parallel to albedo), builds an analytic TBN from
 * the hit triangle's positions+UVs, and perturbs the shading normal N before the
 * NEE sun/light N·L terms. 0 = exact no-op (tangent XY scaled to zero → flat).
 * Tune live: r_rt_normal_scale 1 (authored strength), up to 4 for emphasis. */
float Q3_RTNormalScale(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_normal_scale", "0.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 4.0f) v = 4.0f;
    return v;
}

/* RT lighting rebalance (lightmap-dominant → RT-direct-dominant, toward the
 * RTX-Remix look which uses no Q3 lightmaps). Both default 1.0 = current look.
 * r_rt_lightmap_scale: multiplies the baked-lightmap base term (lower = dim the
 *   lightmap so RT direct + PBR detail reads). Clamp [0..1].
 * r_rt_direct_scale: multiplies the RT direct (sun + local NEE, shadowed) term
 *   (higher = stronger ray-traced direct lighting). Clamp [0..8].
 * Tune live: e.g. r_rt_lightmap_scale 0.35 ; r_rt_direct_scale 3. The ambient
 * floor (rtToneParams.z) keeps shadowed areas from cratering to black. */
float Q3_RTLightmapScale(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_lightmap_scale", "1.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTDirectScale(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_direct_scale", "1.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

/* r_rt_entity_additive_max: per-channel brightness cap applied to ADDITIVE and
 * additive-full entity stages in q3_entity_fragment. Chrome envmap / explosion
 * FX stages pass the .lessEqual depth test (they are in front) but their bright
 * additive specular blooms and reads through dark RT walls. Capping the
 * per-fragment additive output tames the blowout. Non-additive entity draws are
 * passed a huge value (no clamp). Default 2.0. Set high (e.g. 64) to disable. */
float Q3_RTEntityAdditiveMax(void) {
    if (ri.Cvar_Get == NULL) return 2.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_additive_max", "2.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 2.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 256.0f) v = 256.0f;
    return v;
}

float Q3_RTTraceScale(void) {
    if (ri.Cvar_Get == NULL) return 0.34f;
    /* Stage 19: trace resolution independent of the app's post/upscale
     * quality. Default 0.34 is the Stage19 shipped MetalFX-compatible
     * perf point; set 0.5
     * to reproduce the Stage18 trace resolution. */
    cvar_t *cv = ri.Cvar_Get("r_rt_trace_scale", "0.34", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.34f;
    if (v < 0.25f) v = 0.25f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTResolutionScale(void) {
    return Q3_RTTraceScale();
}

float Q3_RTBounces(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    /* Stage 19: shipped perf default disables the one-bounce indirect path.
     * Set 1 to reproduce Stage18's bounce/reflection behavior. */
    cvar_t *cv = ri.Cvar_Get("r_rt_bounces", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 2.0f) v = 2.0f;
    return v;
}

static void Q3_RTStage69DefaultsMigration(void) {
    static qboolean migrationChecked = qfalse;
    if (migrationChecked || ri.Cvar_Get == NULL) {
        return;
    }
    migrationChecked = qtrue;

    cvar_t *marker = ri.Cvar_Get("r_rt_stage69_gi_taa_defaults_migrated", "0", CVAR_ARCHIVE);
    cvar_t *gi = ri.Cvar_Get("r_rt_gi", "1", CVAR_ARCHIVE);
    cvar_t *taa = ri.Cvar_Get("r_rt_taa", "1", CVAR_ARCHIVE);
    cvar_t *taaAlpha = ri.Cvar_Get("r_rt_taa_alpha", "0.02", CVAR_ARCHIVE);
    if (marker && marker->integer != 0) {
        return;
    }

    /* Stage69 archived-default migration. Stage67/68 shipped GI+TAA default
     * off while validation/user approval were pending. Move only stale
     * archived old-default values to the new approved defaults, then mark the
     * migration done so a user can later turn GI/TAA off and keep it off. */
    if (ri.Cvar_Set != NULL) {
        if (gi && gi->value == 0.0f &&
            gi->resetString && !Q_stricmp(gi->resetString, "1")) {
            ri.Cvar_Set("r_rt_gi", "1");
        }
        if (taa && taa->integer == 0 &&
            taa->resetString && !Q_stricmp(taa->resetString, "1")) {
            ri.Cvar_Set("r_rt_taa", "1");
        }
        if (taaAlpha && taaAlpha->value > 0.099f && taaAlpha->value < 0.101f &&
            taaAlpha->resetString && !Q_stricmp(taaAlpha->resetString, "0.02")) {
            ri.Cvar_Set("r_rt_taa_alpha", "0.02");
        }
        ri.Cvar_Set("r_rt_stage69_gi_taa_defaults_migrated", "1");
    }
}

float Q3_RTGI(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    Q3_RTStage69DefaultsMigration();
    /* Stage67/69: real colored single-bounce transport. 0 is an exact no-op
     * and leaves the legacy r_rt_bounces path unchanged; >0 uses the one
     * secondary ray for albedo-colored bounce radiance and suppresses the
     * legacy scalar bounce add to avoid double-counting. The Metal kernel maps
     * value 1 to the approved calibrated visible transport strength. */
    cvar_t *cv = ri.Cvar_Get("r_rt_gi", "1", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 2.0f) v = 2.0f;
    return v;
}

float Q3_RTGICeiling(void) {
    if (ri.Cvar_Get == NULL) return 1.25f;
    /* Per-pixel clamp on the Stage67 one-sample GI add. This is deliberately
     * independent of r_rt_gi so validation can raise/lower the firefly guard
     * without changing the transport strength. */
    cvar_t *cv = ri.Cvar_Get("r_rt_gi_clamp", "1.25", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.25f;
    if (v < 0.05f) v = 0.05f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

int Q3_RTGIBounces(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_rt_gi_bounces", "1", CVAR_ARCHIVE);
    int v = cv ? cv->integer : 1;
    if (v < 1) v = 1;
    if (v > 2) v = 2;
    return v;
}

float Q3_RTDarkDesatStrength(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    /* Stage72: RT direct-light chroma damping for dark, direct-dominated
     * pixels. 0 = exact no-op; 1 = full low-luma blend toward the existing
     * ambient/GI chroma. This is not a post/tonemap/global-desaturation cvar:
     * the kernel applies it only to the direct term before adding it. */
    cvar_t *cv = ri.Cvar_Get("r_rt_dark_desat_strength", "1.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTDarkDesatLuma(void) {
    if (ri.Cvar_Get == NULL) return 1.20f;
    /* Pre-tonemap RT luma knee. Pixels below this are treated as dark; the
     * curve fades out by roughly 2.5x the knee so bright maps keep their
     * authored color. */
    cvar_t *cv = ri.Cvar_Get("r_rt_dark_desat_luma", "1.20", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.20f;
    if (v < 0.02f) v = 0.02f;
    if (v > 2.0f) v = 2.0f;
    return v;
}

float Q3_RTTAA(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    Q3_RTStage69DefaultsMigration();
    // Stage68 MV-TAA fixed the legacy same-pixel smear/noise failure; Stage69
    // makes the approved temporal AA default-on. r_rt_taa 0 remains exact off.
    cvar_t *cv = ri.Cvar_Get("r_rt_taa", "1", CVAR_ARCHIVE);
    return (cv && cv->integer == 0) ? 0.0f : 1.0f;
}

int Q3_SetRTTAA(int enabled) {
    enabled = enabled ? 1 : 0;
    if (ri.Cvar_Get == NULL) return enabled;
    Q3_RTStage69DefaultsMigration();
    ri.Cvar_Get("r_rt_taa", "1", CVAR_ARCHIVE);
    if (ri.Cvar_Set != NULL) {
        ri.Cvar_Set("r_rt_taa", enabled ? "1" : "0");
    }
    return (Q3_RTTAA() > 0.5f) ? 1 : 0;
}

float Q3_RTTAAAlpha(void) {
    if (ri.Cvar_Get == NULL) return 0.02f;
    Q3_RTStage69DefaultsMigration();
    cvar_t *cv = ri.Cvar_Get("r_rt_taa_alpha", "0.02", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.02f;
    if (v < 0.02f) v = 0.02f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTEMAAlpha(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_ema_alpha", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 0.9f) v = 0.9f;
    return v;
}

static void Q3_RTStage82SharpenMigration(void) {
    static qboolean migrationChecked = qfalse;
    if (migrationChecked || ri.Cvar_Get == NULL) {
        return;
    }
    migrationChecked = qtrue;

    cvar_t *marker = ri.Cvar_Get("r_rt_stage82_taa_sharpen_migrated", "0", CVAR_ARCHIVE);
    cvar_t *sharpen = ri.Cvar_Get("r_rt_taa_sharpen", "0.60", CVAR_ARCHIVE);
    if (marker && marker->integer != 0) {
        return;
    }

    /* Stage82 moves the filter from internal-source spacing to the output
     * pixel grid. A measured 0.60 output-grid strength beats the rejected
     * 0.20 internal-grid default without overshoot because the filter is
     * bounded to its local min/max. Migrate only the stale shipped value,
     * then mark it so later user tuning persists. */
    if (ri.Cvar_Set != NULL) {
        if (sharpen && sharpen->value > 0.199f && sharpen->value < 0.201f &&
            sharpen->resetString && !Q_stricmp(sharpen->resetString, "0.60")) {
            ri.Cvar_Set("r_rt_taa_sharpen", "0.60");
        }
        ri.Cvar_Set("r_rt_stage82_taa_sharpen_migrated", "1");
    }
}

float Q3_RTTAASharpen(void) {
    if (ri.Cvar_Get == NULL) return 0.60f;
    Q3_RTStage82SharpenMigration();
    /* Stage82: output-resolution sharpening after the compute upscale.
     * Swift applies this only when r_rt_mix > 0, r_rt_taa is on, and the
     * spatial upscale path is active; raster/native/TAA-off stay zero. */
    cvar_t *cv = ri.Cvar_Get("r_rt_taa_sharpen", "0.60", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.60f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

int Q3_RTDenoise(void) {
    if (ri.Cvar_Get == NULL) return 1;
    /* Stage 18: master denoiser toggle. 0 must preserve the pre-Stage18
     * RT path exactly (raw trace or legacy r_rt_taa accumulator). */
    cvar_t *cv = ri.Cvar_Get("r_rt_denoise", "1", CVAR_ARCHIVE);
    return (cv && cv->integer == 0) ? 0 : 1;
}

int Q3_RTDenoiseMetalFX4(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Batch3 MTL4FX denoiser opt-in.
     *   0 (default) keeps the Stage54 policy exactly: non-Catalyst prefers the
     *     MTL4FX temporal denoised scaler when the OS and device support it and
     *     falls back to the iOS26 MTLFX scaler otherwise, while Catalyst stays
     *     on the legacy denoise path because the iOS26 MetalFX/ANE backend
     *     asserts.
     *   1 force-tries the MTL4FX denoiser even on Catalyst so the MTL4 backend
     *     can be A/B'd against that assertion. Any MTL4FX creation or encode
     *     failure still falls back to the MTLFX/legacy path. */
    cvar_t *cv = ri.Cvar_Get("r_rt_denoise_metalfx4", "0", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_RTPerfHUD(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Stage 19: session-only GPU timing diagnostics. Do not archive; leaving
     * counter sampling enabled across sessions would perturb perf captures.
     * Stage 60 uses value 2 for high-overhead per-reflection-ray attribution;
     * value 1 stays the normal timing HUD so perf matrices are not perturbed
     * by per-ray atomics. */
    cvar_t *cv = ri.Cvar_Get("r_rt_perf_hud", "0", 0);
    return (cv && cv->integer > 0) ? cv->integer : 0;
}

int Q3_MetalFrameDiag(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Stage63: frame-spike timing diagnostics. Session-only: this gates Swift
     * semaphore/drawable/in-flight/command-buffer completion logging and must
     * not persist into normal gameplay/perf captures.
     *   bit 0 (1): log frames that look like spikes
     *   bit 1 (2): log every submitted frame
     */
    cvar_t *cv = ri.Cvar_Get("r_metal_frame_diag", "0", 0);
    int v = cv ? cv->integer : 0;
    if (v < 0) v = 0;
    if (v > 3) v = 3;
    return v;
}

int Q3_RTShadowBudget(void) {
    static qboolean migrationChecked = qfalse;
    if (ri.Cvar_Get == NULL) return 2;
    /* Stage 19/52: local-light shadow-ray budget. 0=sun only,
     * 1=sun+best local, 2=sun+top-2 locals. Stage52 defaults to 2:
     * it materially lifts NV15's authored local-light contribution while
     * staying inside the measured Catalyst perf envelope. The clamp remains
     * 4 for diagnostics/tuning, but 4 is not the default. */
    cvar_t *cv = ri.Cvar_Get("r_rt_shadow_budget", "2", CVAR_ARCHIVE);
    if (!migrationChecked) {
        migrationChecked = qtrue;
        /* Stage52 archived-default migration: Stage19 shipped 0, which
         * disabled all authored local-light direct lighting by default. Move
         * only the stale archived 0 to the new correctness/perf default. */
        if (cv && cv->integer == 0 && cv->resetString && !Q_stricmp(cv->resetString, "2")) {
            if (ri.Cvar_Set != NULL) {
                ri.Cvar_Set("r_rt_shadow_budget", "2");
            }
            return 2;
        }
    }
    int v = cv ? cv->integer : 2;
    if (v < 0) v = 0;
    if (v > 4) v = 4;
    return v;
}

int Q3_RTDebugGBuffer(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Stage 17 session-only debug view:
     * 0 off, 1 motion, 2 normal, 3 depth. Do not archive — this is
     * capture/validation infrastructure for denoise/FI inputs. */
    cvar_t *cv = ri.Cvar_Get("r_rt_debug_gbuffer", "0", 0);
    int v = cv ? cv->integer : 0;
    if (v < 0) v = 0;
    if (v > 3) v = 3;
    return v;
}

int Q3_RTDebugView(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Stage 47 session-only RT color diagnostic:
     * 0 off, 1 raw albedo, 2 sampled lightmap, 3 material slot color,
     * 4 geometric world normal; Debug-only 5 mapped shading normal.
     * The mapped view never replaces the geometric denoiser G-buffer.
     * Do not archive. */
    cvar_t *cv = ri.Cvar_Get("r_rt_debug_view", "0", 0);
    int v = cv ? cv->integer : 0;
    if (v < 0) v = 0;
#if defined(DEBUG) && DEBUG
    if (v > 5) v = 5;
#else
    if (v > 4) v = 4;
#endif
    return v;
}

int Q3_RTEntities(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Default OFF: raster draws weapons/items/HUD on top already. The RT
     * entity AS currently shades entities as debug grey and causes white
     * halos/ghost silhouettes around weapons and pickups when composited.
     * Keep a cvar for A/B testing once real entity RT materials land. */
    cvar_t *cv = ri.Cvar_Get("r_rt_entities", "0", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_RTEntityReflections(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Stage56 feature spike: default OFF. 1 builds/samples the entity AS for
     * secondary reflection rays only; primary RT entity visibility remains
     * governed by r_rt_entities so preserved raster compositing is untouched. */
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_reflections", "0", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_RTEntityShadows(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Direct-light visibility against moving meshes; primary visibility and
     * reflection routing stay independently controlled. */
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_shadows", "1", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

float Q3_RTEntityReflRoughnessMax(void) {
    if (ri.Cvar_Get == NULL) return 0.25f;
    /* Stage60: gate ENTITY-AS traversal for secondary reflection rays to
     * mirror-like surfaces. World reflection rays are unchanged and still use
     * r_rt_refl_roughness_max; this only decides whether the secondary ray
     * additionally traverses the entity AS. */
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_refl_roughness_max", "0.25", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.25f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

int Q3_RTEntityReflASSuspendThreshold(void) {
    if (ri.Cvar_Get == NULL) return 1024;
    /* Stage61: enter-suspend hysteresis threshold. 0 disables demand suspend
     * without changing the default-off r_rt_entity_reflections path. Chosen
     * between Stage60 NV15 (~626 gated rays) and q3tourney5 mirror (~1967). */
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_refl_as_suspend_threshold", "1024", CVAR_ARCHIVE);
    int v = cv ? cv->integer : 1024;
    if (v < 0) v = 0;
    if (v > 1000000) v = 1000000;
    return v;
}

int Q3_RTEntityReflASResumeThreshold(void) {
    if (ri.Cvar_Get == NULL) return 1536;
    /* Stage61: exit-suspend hysteresis threshold. Must exceed the suspend
     * threshold in practice; Swift enforces at least suspend+1. */
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_refl_as_resume_threshold", "1536", CVAR_ARCHIVE);
    int v = cv ? cv->integer : 1536;
    if (v < 0) v = 0;
    if (v > 1000000) v = 1000000;
    return v;
}

int Q3_RTEntityReflASSuspendFrames(void) {
    if (ri.Cvar_Get == NULL) return 30;
    /* Stage61: consecutive below-threshold frames before suspend. */
    cvar_t *cv = ri.Cvar_Get("r_rt_entity_refl_as_suspend_frames", "30", CVAR_ARCHIVE);
    int v = cv ? cv->integer : 30;
    if (v < 0) v = 0;
    if (v > 600) v = 600;
    return v;
}

int Q3_RTPreserveEntities(void) {
    if (ri.Cvar_Get == NULL) return 1;
    /* 1 (default): RT composite is encoded BEFORE the raster entity/HUD
     * passes (MetalView.swift "RT world composite must happen before
     * raster entities/HUD" block), so the viewmodel/pickups always draw
     * on top of the traced world. 0: legacy A/B mode — the composite is
     * deferred until AFTER the main entity pass, reproducing the old
     * "RT world overwrites the gun" behavior for comparison captures.
     * P0.2 of docs/2026-06-10-rt-gap-analysis-vs-rtx-remix.md. */
    cvar_t *cv = ri.Cvar_Get("r_rt_preserve_entities", "1", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

/* Opt-in authored height range. Zero retains legacy parallax for comparison.
 * r_pbr_parallax_scale remains the master disable and legacy fallback only. */
float Q3_PBRDisplacementFactor(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    cvar_t *cv = ri.Cvar_Get("r_pbr_displacement_factor", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (!isfinite(v) || v < 0.0f) return 0.0f;
    return v > 4.0f ? 4.0f : v;
}

float Q3_PBRParallaxScale(void) {
    if (ri.Cvar_Get == NULL) return 0.02f;
    /* Height-map parallax strength for world surfaces that ship a
     * *_height.h.rtex.dds. 0 disables. Default 0.02 is subtle; allow
     * larger diagnostic sweeps so r_pbr_parallax_tint/scale tests can
     * prove whether the MSL UV offset actually changes the image. */
    cvar_t *cv = ri.Cvar_Get("r_pbr_parallax_scale", "0.02", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.02f;
    if (v < 0.0f) v = 0.0f;
    if (v > 2.0f) v = 2.0f;
    return v;
}

int Q3_PBRParallaxTint(void) {
    if (ri.Cvar_Get == NULL) return 0;
    cvar_t *cv = ri.Cvar_Get("r_pbr_parallax_tint", "0", 0);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_RTLights(void) {
    if (ri.Cvar_Get == NULL) return 1;
    /* P1: gates the NEE direct-light + shadow-ray block in rtKernel.
     * Light data is the RTX Remix authored per-map light set baked into
     * Resources/baseq3/pbr/lights/<map>.json. Default ON in RT mode. */
    cvar_t *cv = ri.Cvar_Get("r_rt_lights", "1", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

float Q3_RTLightScale(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    /* Global multiplier mapping Remix-authored intensities (USDA units,
     * up to several hundred) onto our LDR composite. Tune on device. */
    cvar_t *cv = ri.Cvar_Get("r_rt_light_scale", "1.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 100.0f) v = 100.0f;
    return v;
}

int Q3_RTReflections(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Stage 19: shipped perf default disables the one-level specular reflect
     * ray. Set 1 to reproduce Stage18's reflection behavior. */
    cvar_t *cv = ri.Cvar_Get("r_rt_reflections", "0", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

float Q3_RTReflRoughnessMax(void) {
    if (ri.Cvar_Get == NULL) return 0.45f;
    cvar_t *cv = ri.Cvar_Get("r_rt_refl_roughness_max", "0.45", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.45f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

/* Metal 4 render-path gate. 0 (default) = classic MTLCommandQueue path,
 * 1 = Metal 4 (MTL4CommandQueue + argument tables) for the ported passes.
 * Not archived: developer toggle, so a crash-prone in-progress path cannot
 * persist across launches and lock the user out. */
int Q3_Metal4Enabled(void) {
    if (ri.Cvar_Get == NULL) return 0;
    cvar_t *cv = ri.Cvar_Get("r_metal4", "0", 0);
    return (cv && cv->integer != 0) ? 1 : 0;
}

int Q3_RTHDR(void) {
    if (ri.Cvar_Get == NULL) return 1;
    /* P2: keep RT trace/accum in rgba16Float so authored lights/emissives
     * can bloom before final LDR composite. 0 = legacy rgba8 clamp path. */
    cvar_t *cv = ri.Cvar_Get("r_rt_hdr", "1", CVAR_ARCHIVE);
    return (cv && cv->integer == 0) ? 0 : 1;
}

float Q3_RTBloom(void) {
    if (ri.Cvar_Get == NULL) return 0.35f;
    /* P2 quick bloom intensity. This is intentionally modest; use
     * r_rt_light_scale for source strength and this for glow spread. */
    cvar_t *cv = ri.Cvar_Get("r_rt_bloom", "0.35", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.35f;
    if (v < 0.0f) v = 0.0f;
    if (v > 3.0f) v = 3.0f;
    return v;
}

float Q3_RTBloomThreshold(void) {
    if (ri.Cvar_Get == NULL) return 0.85f;
    cvar_t *cv = ri.Cvar_Get("r_rt_bloom_threshold", "0.85", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.85f;
    if (v < 0.0f) v = 0.0f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

/* r_rt_emissive: master scale for AUTHORED emissive (materials.json
 * emissive_intensity) fed into the RT kernel's HDR color. Default 1.0 = ON
 * now that RT emissive slots bind the authored emissive-mask DDS instead of
 * the albedo texture. Set 0 for legacy behavior (additive-stage albedo*0.8
 * only). When > 0, surfaces with an authored emissive (intensity > 0 or an
 * emissive map) get materialParams.x = mapped(authored) * r_rt_emissive, so
 * the authored hot-bits / gothic emissives cross the bloom threshold instead
 * of being crushed to 0.8. Stage27 maps high Remix HDR values with a power
 * compression capped by r_rt_emissive_maxev; tune final brightness with this
 * scale + r_rt_exposure + r_rt_bloom. */
float Q3_RTEmissive(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_emissive", "1.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

/* Stage27 authored-emissive compression ceiling. Values above the old 16.0
 * clamp are power-compressed in Swift, then capped to 16*2^maxEV before the
 * r_rt_emissive user scale is applied. maxEV=0 reproduces the old
 * min(max(authored,1),16) mapping exactly. Default 1 gives strong emitters up
 * to 2x the old base ceiling while preserving authored ordering. */
float Q3_RTEmissiveMaxEV(void) {
    if (ri.Cvar_Get == NULL) return 1.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_emissive_maxev", "1.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 1.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 8.0f) v = 8.0f;
    return v;
}

/* r_rt_emissive_nee: Stage24 authored emissive surface next-event
 * estimation. Default/off preserves the Stage22 path exactly; when enabled
 * Swift builds a small emissive-triangle area-light list and rtKernel casts
 * one extra shadow ray per primary opaque hit toward a sampled emissive
 * triangle. */
int Q3_RTEmissiveNEE(void) {
    if (ri.Cvar_Get == NULL) return 0;
    cvar_t *cv = ri.Cvar_Get("r_rt_emissive_nee", "0", CVAR_ARCHIVE);
    return (cv && cv->integer != 0) ? 1 : 0;
}

/* r_rt_emissive_nee_samples: number of NEE area-light evaluations per
 * RT pixel. Default 1 preserves the original single-sample cost.
 * Higher values reduce fireflies and improve colored-GI coverage at
 * the cost of extra shadow rays. Capped at 4. */
int Q3_RTEmissiveNEESamples(void) {
    if (ri.Cvar_Get == NULL) return 1;
    cvar_t *cv = ri.Cvar_Get("r_rt_emissive_nee_samples", "1", CVAR_ARCHIVE);
    int v = cv ? cv->integer : 1;
    if (v < 1) v = 1;
    if (v > 4) v = 4;
    return v;
}

float Q3_RTBloomRadius(void) {
    if (ri.Cvar_Get == NULL) return 3.0f;
    cvar_t *cv = ri.Cvar_Get("r_rt_bloom_radius", "3.0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 3.0f;
    if (v < 0.5f) v = 0.5f;
    if (v > 12.0f) v = 12.0f;
    return v;
}

float Q3_RTAtmosphereDensity(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    /* Neutral RT distance-fog density in world units. Default 0 keeps
     * historical behavior: RT misses preserve raster sky via alpha=0. */
    cvar_t *cv = ri.Cvar_Get("r_rt_atmosphere_density", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 0.02f) v = 0.02f;
    return v;
}

float Q3_RTAtmosphereGrey(void) {
    if (ri.Cvar_Get == NULL) return 0.22f;
    cvar_t *cv = ri.Cvar_Get("r_rt_atmosphere_grey", "0.22", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.22f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTAtmosphereSkyAlpha(void) {
    if (ri.Cvar_Get == NULL) return 0.0f;
    /* Alpha written by RT primary misses/sky-preserve branches when
     * atmosphere is enabled. 0 keeps raster sky; small values let the
     * grey atmosphere slightly fill void/space maps without a hard plate. */
    cvar_t *cv = ri.Cvar_Get("r_rt_atmosphere_sky_alpha", "0", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.0f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

float Q3_RTAtmosphereMax(void) {
    if (ri.Cvar_Get == NULL) return 0.85f;
    cvar_t *cv = ri.Cvar_Get("r_rt_atmosphere_max", "0.85", CVAR_ARCHIVE);
    float v = cv ? cv->value : 0.85f;
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return v;
}

int Q3_RTDebugEntityMask(void) {
    if (ri.Cvar_Get == NULL) return 0;
    /* Debug view: main-scene entity fragments output solid white,
     * visualizing exactly which pixels the raster entity pass covers —
     * i.e. what survives on top of the RT composite under
     * r_rt_preserve_entities 1. Not archived; debug only. */
    cvar_t *cv = ri.Cvar_Get("r_rt_debug_entity_mask", "0", 0);
    return (cv && cv->integer != 0) ? 1 : 0;
}

/* PBR Phase 6 v2 — map-specific skybox IBL source.
 *
 * r_pbr_ibl_skybox: stem (no _ft/_bk/etc suffix, no .tga extension) of the
 * 6-face Q3 skybox TGAs Swift should load from the pak filesystem to build
 * the IBL environment cubemap. e.g. "env/space1" → loads env/space1_ft.tga,
 * env/space1_bk.tga, env/space1_lf.tga, env/space1_rt.tga, env/space1_up.tga,
 * env/space1_dn.tga. When the cvar is empty OR any of the 6 files cannot
 * be read, Swift falls back to the procedural sky-gradient cube.
 *
 * Default "env/space1" — Q3 stock skybox used in nv15demo's q3dm17 + many
 * DM maps; widest visual coverage for first-run experience.
 *
 * Q3_PBRIBLSkyboxName(out, max_len): writes the current cvar value to `out`
 * (null-terminated). Returns 1 if non-empty, 0 if empty/missing/no ri yet. */
int Q3_PBRIBLSkyboxName(char *out, int max_len) {
    if (out == NULL || max_len <= 0) return 0;
    out[0] = '\0';
    if (ri.Cvar_Get == NULL) {
        Q_strncpyz(out, "env/space1", max_len);
        return 1;
    }
    cvar_t *cv = ri.Cvar_Get("r_pbr_ibl_skybox", "env/space1", CVAR_ARCHIVE);
    if (cv == NULL || cv->string == NULL || cv->string[0] == '\0') return 0;
    Q_strncpyz(out, cv->string, max_len);
    return out[0] != '\0' ? 1 : 0;
}

/* PBR Phase 6 v2 — engine FS bridge for Swift TGA reads.
 *
 * Swift can't read pk3-packed files directly via Bundle paths; this routes
 * through the Q3 engine FS so pak0.pk3 / pak1.pk3 / etc are searched. Mirrors
 * the ri.FS_ReadFile / ri.FS_FreeFile pattern used elsewhere in this TU.
 * Caller MUST call Q3MetalRenderer_FSFreeFile on the returned pointer.
 *
 * Returns: 1 on success with *out_buf set + *out_size populated; 0 on failure
 *   (nothing to free). Thread safety: Q3 engine FS is single-threaded; call
 *   from Swift main thread only (same context where Q3 renderer runs). */
int Q3MetalRenderer_FSReadFile(const char *path, const unsigned char **out_buf, int *out_size) {
    if (out_buf == NULL || out_size == NULL) return 0;
    *out_buf = NULL;
    *out_size = 0;
    if (path == NULL || path[0] == '\0' || ri.FS_ReadFile == NULL) return 0;
    void *fileBuffer = NULL;
    int sz = ri.FS_ReadFile((char *)path, &fileBuffer);
    if (sz <= 0 || fileBuffer == NULL) {
        if (fileBuffer != NULL && ri.FS_FreeFile != NULL) ri.FS_FreeFile(fileBuffer);
        return 0;
    }
    *out_buf = (const unsigned char *)fileBuffer;
    *out_size = sz;
    return 1;
}

void Q3MetalRenderer_FSFreeFile(const unsigned char *buf) {
    if (buf == NULL || ri.FS_FreeFile == NULL) return;
    ri.FS_FreeFile((void *)buf);
}

refexport_t *GetRefAPI(int apiVersion, refimport_t *rimp) {
    static refexport_t re;

    ri = *rimp;

    if (apiVersion != REF_API_VERSION) {
        ri.Printf(PRINT_ALL, "Mismatched REF_API_VERSION: expected %d, got %d\n", REF_API_VERSION, apiVersion);
        return NULL;
    }

    Com_Memset(&re, 0, sizeof(re));

    /* PBR Phase 1 boot: load the RTX Remix material table (one-shot
     * per process). JSON via Q3_PBR_JSON; assets-root via Q3_PBR_ASSETS.
     * Failure is silent — q3_pbr_lookup returns NULL, render path
     * falls through to existing Lambert. */
    q3_pbr_set_log(Q3PBRLogf);
    /* vid_restart may reload the material table or staged asset files. */
    for (int i = 0; i < Q3_METAL_MAX_TEXTURES; ++i) {
        s_textures[i].pbrUsableMaterial = NULL;
    }
    {
        const char *json = getenv("Q3_PBR_JSON");
        const char *root = getenv("Q3_PBR_ASSETS");
        char resolvedJson[1024] = {0};
        char resolvedRoot[1024] = {0};
        const char *resolvedSource = NULL;

        /* Env-var path takes precedence (debug / dev). Otherwise resolve
         * the staged subset from either the writable Documents/baseq3
         * seed (Catalyst/device copy workflow) or the app bundle resource
         * root. This keeps PBR alive when the bundle was built with a
         * baseq3-skip/minimal-resource profile but Documents was seeded. */
        if (!(json && root && json[0] && root[0])) {
            extern const char *Sys_DefaultBasePath(void);  /* ios_main.m */
            extern const char *Sys_DefaultHomePath(void);  /* ios_main.m */
            const char *candidateBase[2];
            const char *candidateLabel[2] = { "documents", "bundle" };
            int pbrCandidate;

            candidateBase[0] = Sys_DefaultHomePath();
            candidateBase[1] = Sys_DefaultBasePath();

            for (pbrCandidate = 0; pbrCandidate < 2; ++pbrCandidate) {
                const char *base = candidateBase[pbrCandidate];
                struct stat st;
                if (base == NULL || base[0] == '\0') {
                    continue;
                }
                Q_strncpyz(resolvedRoot, base, sizeof(resolvedRoot));
                Q_strcat(resolvedRoot, sizeof(resolvedRoot), "/baseq3/pbr");
                Q_strncpyz(resolvedJson, resolvedRoot, sizeof(resolvedJson));
                Q_strcat(resolvedJson, sizeof(resolvedJson), "/materials.json");
                if (stat(resolvedJson, &st) == 0 && st.st_size > 0) {
                    json = resolvedJson;
                    root = resolvedRoot;
                    resolvedSource = candidateLabel[pbrCandidate];
                    break;
                }
            }
        } else {
            resolvedSource = "env";
        }

        MetalTelemetryPrintf("metal_pbr_boot", PRINT_ALL,
            "[Q3-PBR] boot source=%s json=%s root=%s\n",
            resolvedSource ? resolvedSource : "(none)",
            json ? json : "(none)", root ? root : "(none)");
        if (json && root && json[0] && root[0]) {
            int n = q3_pbr_table_load(json, root);
            MetalTelemetryPrintf("metal_pbr_boot", PRINT_ALL,
                "[Q3-PBR] table_load returned %d materials (named=%d)\n",
                n, q3_pbr_named_count());
        }
    }

    re.Shutdown = RE_Shutdown;
    re.BeginRegistration = RE_BeginRegistration;
    re.RegisterModel = RE_RegisterModel;
    re.RegisterSkin = RE_RegisterSkin;
    re.RegisterShader = RE_RegisterShader;
    re.RegisterShaderNoMip = RE_RegisterShaderNoMip;
    re.LoadWorld = RE_LoadWorldMap;
    re.SetWorldVisData = RE_SetWorldVisData;
    re.EndRegistration = RE_EndRegistration;
    re.BeginFrame = RE_BeginFrame;
    re.EndFrame = RE_EndFrame;
    re.MarkFragments = R_MarkFragments;
    re.LerpTag = R_LerpTag;
    re.ModelBounds = R_ModelBounds;
    re.ClearScene = RE_ClearScene;
    re.AddRefEntityToScene = RE_AddRefEntityToScene;
    re.AddPolyToScene = RE_AddPolyToScene;
    re.LightForPoint = R_LightForPoint;
    re.AddLightToScene = RE_AddLightToScene;
    re.AddAdditiveLightToScene = RE_AddAdditiveLightToScene;
    re.AddLinearLightToScene = RE_AddLinearLightToScene;
    re.RenderScene = RE_RenderScene;
    re.SetColor = RE_SetColor;
    re.DrawStretchPic = RE_StretchPic;
    re.DrawStretchRaw = RE_StretchRaw;
    re.UploadCinematic = RE_UploadCinematic;
    re.RegisterFont = RE_RegisterFont;
    re.RemapShader = RE_RemapShader;
    re.GetEntityToken = RE_GetEntityToken;
    re.inPVS = R_inPVS;
    re.TakeVideoFrame = RE_TakeVideoFrame;
    re.SetColorMappings = R_SetColorMappings;
    re.ThrottleBackend = RE_ThrottleBackend;
    re.FinishBloom = RE_FinishBloom;
    re.CanMinimize = RE_CanMinimize;
    re.GetConfig = RE_GetConfig;
    re.VertexLighting = RE_VertexLighting;
    re.SyncRender = RE_SyncRender;

    ri.Printf(PRINT_ALL, "=== Metal Stub Renderer Initialized ===\n");
    return &re;
}

/* STANDALONE stub — CD key not used on iOS */
#ifdef STANDALONE
#include "../qcommon/q_shared.h"
qboolean UI_usesUniqueCDKey(void) { return qfalse; }
#endif
