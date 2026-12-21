// livewall: a slow, animated wallpaper for Hyprland (any compositor with
// wlr-layer-shell). One style is picked at random on start: a drifting
// Delaunay mesh, Voronoi cells or topographic contour lines. Colours come from
// the theme script's colors.css; SIGUSR1 reloads them with a short crossfade.
//
// It draws only when the compositor asks for a frame (wl_surface.frame), at
// most `fps` times a second. A hidden or switched-off screen gets no frame
// callbacks, so livewall then sleeps in poll() and uses no CPU or GPU.
//
// Usage: livewall [delaunay|voronoi|contour]   (no argument: random from config)
// Config: $XDG_CONFIG_HOME/livewall/config, see the one in the dotfiles.

#define _GNU_SOURCE
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/signalfd.h>
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <wayland-client.h>
#include <wayland-egl.h>

#include "wlr-layer-shell-unstable-v1-client-protocol.h"

/* ---------------------------------------------------------------- settings */

enum { DELAUNAY, VORONOI, CONTOUR, NSTYLES };
static const char *STYLE_NAMES[NSTYLES] = {"delaunay", "voronoi", "contour"};

// palette slots, named as in colors.css
enum { BG_DEEP, BG, BG_ALT, SURFACE, SURFACE_ALT, OVERLAY, MUTED, FG, ACCENT, ACCENT2, NSLOTS };
static const char *SLOT_NAMES[NSLOTS] = {"bg_deep", "bg", "bg_alt", "surface", "surface_alt",
                                         "overlay", "muted", "fg", "accent", "accent2"};

typedef struct {
    double speed, scale, strength;
    int from, to; // gradient between two palette slots
} Style;

static Style styles[NSTYLES] = {
    [DELAUNAY] = {1.0, 1.25, 0.40, BG_DEEP, BG_DEEP},
    [VORONOI] = {0.5, 0.75, 0.50, BG_DEEP, SURFACE},
    [CONTOUR] = {0.1, 1.00, 0.75, BG_DEEP, BG_ALT},
};
static int enabled[NSTYLES] = {1, 1, 1};
static double fps = 15;
static int accent_cfg = -1; // -1: accent or accent2 at random

/* ------------------------------------------------------------------ helpers */

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static double rnd(void) { // uniform in [0, 1)
    static int seeded;
    if (!seeded) {
        unsigned int s;
        if (getrandom(&s, sizeof s, 0) != sizeof s) s = (unsigned int)time(NULL) ^ getpid();
        srand(s);
        seeded = 1;
    }
    return rand() / (RAND_MAX + 1.0);
}

static void die(const char *msg) {
    fprintf(stderr, "livewall: %s\n", msg);
    exit(1);
}

static int slot_index(const char *name) {
    for (int i = 0; i < NSLOTS; i++)
        if (!strcmp(name, SLOT_NAMES[i])) return i;
    return -1;
}

static int style_index(const char *name) {
    for (int i = 0; i < NSTYLES; i++)
        if (!strcmp(name, STYLE_NAMES[i])) return i;
    return -1;
}

static char *xdg_path(const char *env, const char *fallback, const char *rest) {
    static char buf[4][1024];
    static int n;
    char *out = buf[n++ % 4];
    const char *base = getenv(env);
    if (base && *base) snprintf(out, 1024, "%s/%s", base, rest);
    else snprintf(out, 1024, "%s/%s/%s", getenv("HOME"), fallback, rest);
    return out;
}

/* ------------------------------------------------------------------- config */

static void load_config(void) {
    FILE *f = fopen(xdg_path("XDG_CONFIG_HOME", ".config", "livewall/config"), "r");
    if (!f) return;
    char line[512], key[128], val[384];
    while (fgets(line, sizeof line, f)) {
        char *p = line + strspn(line, " \t");
        if (*p == '#' || *p == '\n' || !*p) continue;
        if (sscanf(p, "%127[^= \t] = %383[^\n#]", key, val) != 2) continue;
        for (char *e = val + strlen(val); e > val && (e[-1] == ' ' || e[-1] == '\t'); ) *--e = 0;
        if (!strcmp(key, "styles")) {
            int any = 0, on[NSTYLES] = {0};
            for (char *tok = strtok(val, " \t,"); tok; tok = strtok(NULL, " \t,")) {
                int s = style_index(tok);
                if (s >= 0) on[s] = any = 1;
                else fprintf(stderr, "livewall: unknown style '%s'\n", tok);
            }
            if (any) memcpy(enabled, on, sizeof on);
        } else if (!strcmp(key, "fps")) {
            double v = atof(val);
            if (v >= 1 && v <= 240) fps = v;
        } else if (!strcmp(key, "accent")) {
            accent_cfg = !strcmp(val, "accent") ? ACCENT : !strcmp(val, "accent2") ? ACCENT2 : -1;
        } else {
            char *dot = strchr(key, '.');
            int s = dot ? (*dot = 0, style_index(key)) : -1;
            if (s < 0) { fprintf(stderr, "livewall: unknown setting '%s'\n", key); continue; }
            const char *k = dot + 1;
            if (!strcmp(k, "speed")) styles[s].speed = atof(val);
            else if (!strcmp(k, "scale")) styles[s].scale = fmax(0.1, atof(val));
            else if (!strcmp(k, "strength")) styles[s].strength = atof(val);
            else if (!strcmp(k, "from") || !strcmp(k, "to")) {
                int i = slot_index(val);
                if (i < 0) fprintf(stderr, "livewall: unknown colour '%s'\n", val);
                else if (!strcmp(k, "from")) styles[s].from = i;
                else styles[s].to = i;
            } else fprintf(stderr, "livewall: unknown setting '%s.%s'\n", key, k);
        }
    }
    fclose(f);
}

/* ------------------------------------------------------------------ palette */

typedef float Pal[NSLOTS][3];
// dune-dark, used until colors.css can be read
static Pal pal_old, pal_new = {
    {.082, .071, .059}, {.110, .094, .078}, {.157, .137, .118}, {.204, .176, .153}, {.278, .247, .212},
    {.471, .420, .361}, {.604, .541, .463}, {.937, .890, .816}, {.898, .635, .286}, {.965, .557, .412},
};
static double fade_start = -10;
#define FADE_SECONDS 1.2

static void load_palette(void) {
    FILE *f = fopen(xdg_path("XDG_STATE_HOME", ".local/state", "theme/current/colors.css"), "r");
    if (!f) { fprintf(stderr, "livewall: no colors.css, using built-in colours\n"); return; }
    Pal p;
    memcpy(p, pal_new, sizeof p);
    char line[256], name[64];
    unsigned int r, g, b;
    while (fgets(line, sizeof line, f))
        if (sscanf(line, "@define-color %63s #%2x%2x%2x", name, &r, &g, &b) == 4) {
            int i = slot_index(name);
            if (i >= 0) p[i][0] = r / 255.f, p[i][1] = g / 255.f, p[i][2] = b / 255.f;
        }
    fclose(f);
    memcpy(pal_new, p, sizeof p);
}

static void current_palette(Pal out, double t) {
    double f = (t - fade_start) / FADE_SECONDS;
    f = f < 0 ? 0 : f > 1 ? 1 : f;
    f = f * f * (3 - 2 * f);
    for (int i = 0; i < NSLOTS; i++)
        for (int c = 0; c < 3; c++) out[i][c] = pal_old[i][c] + (pal_new[i][c] - pal_old[i][c]) * f;
}

/* ------------------------------------------------------------------ shaders */

#define GLSL_HEAD \
    "#version 300 es\nprecision highp float;precision highp int;\n" \
    "uniform vec2 uRes;uniform float uT,uS,uK;uniform vec3 uA,uB,uC,uLine;uniform vec2 uSeed;out vec4 o;\n" \
    "float dith(){return (fract(sin(dot(gl_FragCoord.xy,vec2(12.9898,78.233)))*43758.5453)-.5)/255.;}\n"

static const char *NOISE =
    "vec3 m289(vec3 x){return x-floor(x*(1./289.))*289.;}\n"
    "vec4 m289(vec4 x){return x-floor(x*(1./289.))*289.;}\n"
    "vec4 perm(vec4 x){return m289(((x*34.)+1.)*x);}\n"
    "float snoise(vec3 v){\n"
    " const vec2 C=vec2(1./6.,1./3.);const vec4 D=vec4(0.,.5,1.,2.);\n"
    " vec3 i=floor(v+dot(v,C.yyy));vec3 x0=v-i+dot(i,C.xxx);\n"
    " vec3 g=step(x0.yzx,x0.xyz);vec3 l=1.-g;vec3 i1=min(g.xyz,l.zxy);vec3 i2=max(g.xyz,l.zxy);\n"
    " vec3 x1=x0-i1+C.xxx;vec3 x2=x0-i2+C.yyy;vec3 x3=x0-D.yyy;i=m289(i);\n"
    " vec4 p=perm(perm(perm(i.z+vec4(0.,i1.z,i2.z,1.))+i.y+vec4(0.,i1.y,i2.y,1.))+i.x+vec4(0.,i1.x,i2.x,1.));\n"
    " vec3 ns=.142857142857*D.wyz-D.xzx;vec4 j=p-49.*floor(p*ns.z*ns.z);\n"
    " vec4 x_=floor(j*ns.z);vec4 y_=floor(j-7.*x_);vec4 x=x_*ns.x+ns.yyyy;vec4 y=y_*ns.x+ns.yyyy;vec4 h=1.-abs(x)-abs(y);\n"
    " vec4 b0=vec4(x.xy,y.xy);vec4 b1=vec4(x.zw,y.zw);vec4 s0=floor(b0)*2.+1.;vec4 s1=floor(b1)*2.+1.;vec4 sh=-step(h,vec4(0.));\n"
    " vec4 a0=b0.xzyw+s0.xzyw*sh.xxyy;vec4 a1=b1.xzyw+s1.xzyw*sh.zzww;\n"
    " vec3 p0=vec3(a0.xy,h.x);vec3 p1=vec3(a0.zw,h.y);vec3 p2=vec3(a1.xy,h.z);vec3 p3=vec3(a1.zw,h.w);\n"
    " vec4 nr=1.79284291400159-.85373472095314*vec4(dot(p0,p0),dot(p1,p1),dot(p2,p2),dot(p3,p3));\n"
    " p0*=nr.x;p1*=nr.y;p2*=nr.z;p3*=nr.w;\n"
    " vec4 m=max(.6-vec4(dot(x0,x0),dot(x1,x1),dot(x2,x2),dot(x3,x3)),0.);m=m*m;\n"
    " return 42.*dot(m*m,vec4(dot(p0,x0),dot(p1,x1),dot(p2,x2),dot(p3,x3)));}\n"
    "float fbm(vec2 p,float t){float s=0.,a=.5;for(int i=0;i<4;i++){s+=a*snoise(vec3(p,t));p=p*2.03+vec2(17.1,9.3);t*=1.4;a*=.5;}return s;}\n";

// Topographic lines over slowly changing fbm terrain; every fifth line in the highlight colour.
static const char *CONTOUR_FS =
    "void main(){\n"
    " vec2 p=gl_FragCoord.xy/uRes.y*1.6/uS+uSeed;float t=uT*.04;\n"
    " float n=fbm(p*.7,t);float lv=n*12.;float f=fract(lv);\n"
    " float d=min(f,1.-f)/fwidth(lv);float idx=floor(lv+.5);bool mj=mod(idx,5.)==0.;\n"
    " float line=1.-smoothstep(mj?.9:.4,mj?2.:1.3,d);\n"
    " vec3 bg=mix(uA,uB,smoothstep(-.6,.7,n));\n"
    " vec3 lc=mj?uC:uLine;\n"
    " o=vec4(mix(bg,lc,line*(mj?uK:.45))+dith(),1);}\n";

// Drifting Voronoi cells with thin borders (iq's exact border distance); about 1 in 10 tinted.
static const char *VORONOI_FS =
    // Integer cell hash (pcg2d): a float sin() hash of cell+seed rounds differently on some GPUs
    // (Intel) depending on how the sum is evaluated, giving seams along one row and column.
    "vec2 h2(ivec2 c){uvec2 v=uvec2(c)*1664525u+1013904223u;v.x+=v.y*1664525u;v.y+=v.x*1664525u;v^=v>>16u;\n"
    " v.x+=v.y*1664525u;v.y+=v.x*1664525u;v^=v>>16u;return vec2(v>>8u)*(1./16777216.);}\n"
    "void main(){\n"
    " vec2 x=gl_FragCoord.xy/uRes.y*4./uS;float t=uT*.15;\n"
    " vec2 f=fract(x),mg=vec2(0),mr=vec2(0);ivec2 n=ivec2(floor(x))+ivec2(uSeed*1000.);float md=8.;\n"
    " for(int j=-1;j<=1;j++)for(int i=-1;i<=1;i++){vec2 g=vec2(i,j);vec2 q=h2(n+ivec2(i,j));q=.5+.36*sin(t*(.6+.6*q.yx)+6.2831*q);vec2 r=g+q-f;float d=dot(r,r);if(d<md){md=d;mr=r;mg=g;}}\n"
    " md=8.;\n"
    " for(int j=-2;j<=2;j++)for(int i=-2;i<=2;i++){vec2 g=mg+vec2(i,j);vec2 q=h2(n+ivec2(g));q=.5+.36*sin(t*(.6+.6*q.yx)+6.2831*q);vec2 r=g+q-f;if(dot(mr-r,mr-r)>1e-5)md=min(md,dot(.5*(mr+r),normalize(r-mr)));}\n"
    " vec2 h=h2(n+ivec2(mg));float px=fwidth(x.x);\n"
    " vec3 fill=mix(uA,uB,h.x);\n"
    " fill=mix(fill,uC,step(.9,h.y)*uK);\n"
    " fill*=1.-.12*smoothstep(.0,.6,length(mr));\n"
    " float edge=1.-smoothstep(px*.6,px*1.8,md);\n"
    " o=vec4(mix(fill,uLine,edge*.7)+dith(),1);}\n";

static const char *FULL_VS =
    "#version 300 es\nvoid main(){vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2);gl_Position=vec4(p*2.-1.,0,1);}\n";

static const char *MESH_VS =
    "#version 300 es\nuniform vec2 uRes;in vec2 a;in vec3 c;out vec3 v;\n"
    "void main(){vec2 q=a/uRes*2.-1.;gl_Position=vec4(q.x,-q.y,0,1);v=c;}\n";
static const char *MESH_FS =
    "#version 300 es\nprecision highp float;in vec3 v;out vec4 o;\n"
    "float dith(){return (fract(sin(dot(gl_FragCoord.xy,vec2(12.9898,78.233)))*43758.5453)-.5)/255.;}\n"
    "void main(){o=vec4(v+dith(),1);}\n";

typedef struct {
    GLuint prog;
    GLint uRes, uT, uS, uK, uA, uB, uC, uLine, uSeed;
} Prog;

static GLuint compile(GLenum type, const char *const *src, int n) {
    GLuint sh = glCreateShader(type);
    glShaderSource(sh, n, src, NULL);
    glCompileShader(sh);
    GLint ok;
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048];
        glGetShaderInfoLog(sh, sizeof log, NULL, log);
        fprintf(stderr, "livewall: shader error:\n%s\n", log);
        exit(1);
    }
    return sh;
}

static Prog make_prog(const char *vs, const char *const *fs, int nfs) {
    Prog p;
    p.prog = glCreateProgram();
    glAttachShader(p.prog, compile(GL_VERTEX_SHADER, &vs, 1));
    glAttachShader(p.prog, compile(GL_FRAGMENT_SHADER, fs, nfs));
    glBindAttribLocation(p.prog, 0, "a");
    glBindAttribLocation(p.prog, 1, "c");
    glLinkProgram(p.prog);
    GLint ok;
    glGetProgramiv(p.prog, GL_LINK_STATUS, &ok);
    if (!ok) die("shader link failed");
#define U(n) p.n = glGetUniformLocation(p.prog, #n)
    U(uRes); U(uT); U(uS); U(uK); U(uA); U(uB); U(uC); U(uLine); U(uSeed);
#undef U
    return p;
}

/* --------------------------------------------------------------- the scene */

static int style;           // the one picked on start
static int accent;          // ACCENT or ACCENT2
static float seed[2];       // noise offset, new every start
static double band_angle;   // Delaunay highlight band: 10-80 or 100-170 degrees
static Prog prog_full, prog_mesh;
static GLuint vao_empty, vao_mesh, vbo_mesh;
static double t_start;

typedef struct {
    int n, ntri;
    double sp;
    double *bx, *by, *ph, *fr; // base position, 3 phases and 3 frequencies per point
    double *px, *pz;           // current position and height
    int *tri;
    float *verts;
} Mesh;

// Bowyer-Watson; fine for the few hundred points a screen needs, and only run on resize.
static int delaunay(const double *P, int n, int **out) {
    typedef struct { int a, b, c; double x, y, r2; } T;
    int cap = 8 * n + 16, nt = 0;
    T *t = malloc(cap * sizeof *t);
    double *Q = malloc((n + 3) * 2 * sizeof *Q);
    memcpy(Q, P, n * 2 * sizeof *Q);
    double minx = 1e18, miny = 1e18, maxx = -1e18, maxy = -1e18;
    for (int i = 0; i < n; i++) {
        minx = fmin(minx, P[2 * i]); maxx = fmax(maxx, P[2 * i]);
        miny = fmin(miny, P[2 * i + 1]); maxy = fmax(maxy, P[2 * i + 1]);
    }
    double d = fmax(maxx - minx, maxy - miny) * 20, cx = (minx + maxx) / 2, cy = (miny + maxy) / 2;
    Q[2 * n] = cx - d, Q[2 * n + 1] = cy - d;
    Q[2 * n + 2] = cx + d, Q[2 * n + 3] = cy - d;
    Q[2 * n + 4] = cx, Q[2 * n + 5] = cy + d;
#define CIRC(T_)                                                                                   \
    do {                                                                                           \
        double ax = Q[2 * (T_).a], ay = Q[2 * (T_).a + 1], bx = Q[2 * (T_).b], by = Q[2 * (T_).b + 1], \
               qx = Q[2 * (T_).c], qy = Q[2 * (T_).c + 1];                                        \
        double D = 2 * (ax * (by - qy) + bx * (qy - ay) + qx * (ay - by));                         \
        double a2 = ax * ax + ay * ay, b2 = bx * bx + by * by, c2 = qx * qx + qy * qy;              \
        (T_).x = (a2 * (by - qy) + b2 * (qy - ay) + c2 * (ay - by)) / D;                           \
        (T_).y = (a2 * (qx - bx) + b2 * (ax - qx) + c2 * (bx - ax)) / D;                           \
        (T_).r2 = ((T_).x - ax) * ((T_).x - ax) + ((T_).y - ay) * ((T_).y - ay);                   \
    } while (0)
    t[nt] = (T){n, n + 1, n + 2, 0, 0, 0};
    CIRC(t[nt]);
    nt++;
    int ecap = 256, *edges = malloc(ecap * 2 * sizeof *edges);
    for (int i = 0; i < n; i++) {
        double x = Q[2 * i], y = Q[2 * i + 1];
        int ne = 0;
        for (int k = 0; k < nt;) {
            double dx = x - t[k].x, dy = y - t[k].y;
            if (dx * dx + dy * dy < t[k].r2) {
                int e[6] = {t[k].a, t[k].b, t[k].b, t[k].c, t[k].c, t[k].a};
                for (int j = 0; j < 3; j++) {
                    if (ne + 1 > ecap) edges = realloc(edges, (ecap *= 2) * 2 * sizeof *edges);
                    edges[2 * ne] = e[2 * j], edges[2 * ne + 1] = e[2 * j + 1];
                    ne++;
                }
                t[k] = t[--nt];
            } else k++;
        }
        for (int a = 0; a < ne; a++) { // an edge shared by two removed triangles is inside the hole
            int dup = 0;
            for (int b = 0; b < ne; b++)
                if (a != b && edges[2 * a] == edges[2 * b + 1] && edges[2 * a + 1] == edges[2 * b]) dup = 1;
            if (dup) continue;
            if (nt >= cap) t = realloc(t, (cap *= 2) * sizeof *t);
            t[nt] = (T){edges[2 * a], edges[2 * a + 1], i, 0, 0, 0};
            CIRC(t[nt]);
            nt++;
        }
    }
#undef CIRC
    int *res = malloc(nt * 3 * sizeof *res), m = 0;
    for (int k = 0; k < nt; k++)
        if (t[k].a < n && t[k].b < n && t[k].c < n)
            res[3 * m] = t[k].a, res[3 * m + 1] = t[k].b, res[3 * m + 2] = t[k].c, m++;
    free(t); free(Q); free(edges);
    *out = res;
    return m;
}

static void mesh_free(Mesh *m) {
    free(m->bx); free(m->by); free(m->ph); free(m->fr);
    free(m->px); free(m->pz); free(m->tri); free(m->verts);
    memset(m, 0, sizeof *m);
}

static void mesh_build(Mesh *m, int W, int H, int scale) {
    mesh_free(m);
    double sp = 110 * styles[DELAUNAY].scale * scale;
    int cols = (int)ceil(W / sp) + 4, rows = (int)ceil(H / (sp * .9)) + 4, n = cols * rows;
    m->n = n, m->sp = sp;
    m->bx = malloc(n * sizeof(double)); m->by = malloc(n * sizeof(double));
    m->ph = malloc(n * 3 * sizeof(double)); m->fr = malloc(n * 3 * sizeof(double));
    m->px = malloc(n * 2 * sizeof(double)); m->pz = malloc(n * sizeof(double));
    int k = 0;
    for (int j = 0; j < rows; j++)
        for (int i = 0; i < cols; i++, k++) {
            m->bx[k] = (i - 2 + (j % 2) * .5 + (rnd() - .5) * .5) * sp;
            m->by[k] = (j - 2 + (rnd() - .5) * .5) * sp * .9;
            for (int q = 0; q < 3; q++) m->ph[k * 3 + q] = rnd() * 6.283, m->fr[k * 3 + q] = .55 + rnd() * .9;
        }
    // triangulate the rest positions once; the points then drift within ~a quarter of the spacing
    double *base = malloc(n * 2 * sizeof *base);
    for (int i = 0; i < n; i++) base[2 * i] = m->bx[i], base[2 * i + 1] = m->by[i];
    m->ntri = delaunay(base, n, &m->tri);
    free(base);
    m->verts = malloc(m->ntri * 3 * 5 * sizeof(float));
}

static void mesh_draw(Mesh *m, int W, int H, double T, Pal pal) {
    const Style *s = &styles[DELAUNAY];
    double t = T * .25, a = m->sp * .24;
    for (int k = 0; k < m->n; k++) {
        m->px[2 * k] = m->bx[k] + a * sin(t * m->fr[3 * k] + m->ph[3 * k]);
        m->px[2 * k + 1] = m->by[k] + a * sin(t * m->fr[3 * k + 1] + m->ph[3 * k + 1]);
        m->pz[k] = m->sp * .45 * sin(t * m->fr[3 * k + 2] * .8 + m->ph[3 * k + 2]);
    }
    double lx = cos(t * .05) * .5, ly = -.5, lz = .75, ll = sqrt(lx * lx + ly * ly + lz * lz);
    double ar = (double)W / H, hx = ar / 2, hy = .5;
    double bnx = -sin(band_angle), bny = cos(band_angle);
    const float *A = pal[s->from], *B = pal[s->to], *C = pal[accent];
    float *v = m->verts;
    for (int i = 0; i < m->ntri; i++) {
        int ia = m->tri[3 * i], ib = m->tri[3 * i + 1], ic = m->tri[3 * i + 2];
        double ax = m->px[2 * ia], ay = m->px[2 * ia + 1], bx = m->px[2 * ib], by = m->px[2 * ib + 1],
               cx = m->px[2 * ic], cy = m->px[2 * ic + 1];
        double ux = bx - ax, uy = by - ay, uz = m->pz[ib] - m->pz[ia];
        double vx = cx - ax, vy = cy - ay, vz = m->pz[ic] - m->pz[ia];
        double nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
        if (nz < 0) nx = -nx, ny = -ny, nz = -nz;
        double len = sqrt(nx * nx + ny * ny + nz * nz);
        double lam = len > 0 ? fmax(0, (nx * lx + ny * ly + nz * lz) / (len * ll)) : 0;
        double mx = (ax + bx + cx) / (3 * H), my = (ay + by + cy) / (3 * H);
        double g = .5 + .5 * sin(mx * 1.7 + t * .11) * cos(my * 2.1 - t * .08);
        double band = (mx - hx) * bnx + (my - hy) * bny;
        double hl = s->strength * exp(-band * band / .09);
        double sh = .78 + .32 * lam;
        float col[3];
        for (int q = 0; q < 3; q++) col[q] = (float)(((A[q] * (1 - g) + B[q] * g) * (1 - hl) + C[q] * hl) * sh);
        const int idx[3] = {ia, ib, ic};
        for (int j = 0; j < 3; j++) {
            *v++ = (float)m->px[2 * idx[j]];
            *v++ = (float)m->px[2 * idx[j] + 1];
            *v++ = col[0]; *v++ = col[1]; *v++ = col[2];
        }
    }
    glUseProgram(prog_mesh.prog);
    glUniform2f(prog_mesh.uRes, W, H);
    glBindVertexArray(vao_mesh);
    glBindBuffer(GL_ARRAY_BUFFER, vbo_mesh);
    glBufferData(GL_ARRAY_BUFFER, m->ntri * 3 * 5 * sizeof(float), m->verts, GL_STREAM_DRAW);
    glDrawArrays(GL_TRIANGLES, 0, m->ntri * 3);
}

static void shader_draw(int W, int H, double T, Pal pal) {
    const Style *s = &styles[style];
    glUseProgram(prog_full.prog);
    glBindVertexArray(vao_empty);
    glUniform2f(prog_full.uRes, W, H);
    glUniform1f(prog_full.uT, (float)T);
    glUniform1f(prog_full.uS, (float)s->scale);
    glUniform1f(prog_full.uK, (float)s->strength);
    glUniform3fv(prog_full.uA, 1, pal[s->from]);
    glUniform3fv(prog_full.uB, 1, pal[s->to]);
    glUniform3fv(prog_full.uC, 1, pal[accent]);
    glUniform3fv(prog_full.uLine, 1, pal[OVERLAY]);
    glUniform2f(prog_full.uSeed, seed[0], seed[1]);
    glDrawArrays(GL_TRIANGLES, 0, 3);
}

/* ------------------------------------------------------------------ wayland */

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct zwlr_layer_shell_v1 *layer_shell;
static EGLDisplay egl_dpy;
static EGLConfig egl_cfg;
static EGLContext egl_ctx;
static int timer_fd;

struct output {
    struct wl_list link;
    uint32_t name;
    struct wl_output *wl;
    int32_t scale;
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *layer;
    struct wl_egl_window *egl_win;
    EGLSurface egl_surf;
    struct wl_callback *frame_cb;
    int w, h;       // buffer size in pixels
    int ready;      // the compositor wants a new frame
    double due;     // earliest time for it, from the fps cap
    Mesh mesh;
};
static struct wl_list outputs;

static void schedule(void);
static const struct wl_callback_listener frame_listener;

static void render(struct output *o, double t) {
    if (!eglMakeCurrent(egl_dpy, o->egl_surf, o->egl_surf, egl_ctx)) return;
    glViewport(0, 0, o->w, o->h);
    Pal pal;
    current_palette(pal, t);
    double T = (t - t_start) * styles[style].speed;
    if (style == DELAUNAY) {
        if (!o->mesh.n) mesh_build(&o->mesh, o->w, o->h, o->scale);
        mesh_draw(&o->mesh, o->w, o->h, T, pal);
    } else shader_draw(o->w, o->h, T, pal);
    o->ready = 0;
    o->due = t + 1.0 / fps;
    static int frames, stats = -1;
    static double since;
    if (stats < 0) stats = getenv("LIVEWALL_STATS") != NULL, since = t;
    if (stats && ++frames && t - since >= 5) { // LIVEWALL_STATS=1: frames drawn per second
        fprintf(stderr, "livewall: %.1f frames/s\n", frames / (t - since));
        frames = 0, since = t;
    }
    o->frame_cb = wl_surface_frame(o->surface);
    wl_callback_add_listener(o->frame_cb, &frame_listener, o);
    eglSwapBuffers(egl_dpy, o->egl_surf); // commits the surface
}

static void frame_done(void *data, struct wl_callback *cb, uint32_t ms) {
    (void)ms;
    struct output *o = data;
    wl_callback_destroy(cb);
    o->frame_cb = NULL;
    o->ready = 1;
    schedule();
}
static const struct wl_callback_listener frame_listener = {.done = frame_done};

// Arm the timer for the earliest output that may draw; with none, the timer stays off.
static void schedule(void) {
    double first = INFINITY;
    struct output *o;
    wl_list_for_each(o, &outputs, link) if (o->ready && o->egl_surf && o->due < first) first = o->due;
    struct itimerspec its = {0};
    if (isfinite(first)) {
        first = fmax(first, now() + 1e-4);
        its.it_value.tv_sec = (time_t)first;
        its.it_value.tv_nsec = (long)((first - (time_t)first) * 1e9);
    }
    timerfd_settime(timer_fd, TFD_TIMER_ABSTIME, &its, NULL);
}

static void on_timer(void) {
    uint64_t n;
    if (read(timer_fd, &n, sizeof n) < 0) {}
    double t = now();
    struct output *o;
    wl_list_for_each(o, &outputs, link) if (o->ready && o->egl_surf && o->due <= t + 2e-3) render(o, t);
    schedule();
}

static void layer_configure(void *data, struct zwlr_layer_surface_v1 *ls, uint32_t serial, uint32_t w, uint32_t h) {
    struct output *o = data;
    zwlr_layer_surface_v1_ack_configure(ls, serial);
    int bw = (int)w * o->scale, bh = (int)h * o->scale;
    if (!o->egl_win) {
        o->egl_win = wl_egl_window_create(o->surface, bw, bh);
        o->egl_surf = eglCreatePlatformWindowSurface(egl_dpy, egl_cfg, o->egl_win, NULL);
        if (o->egl_surf == EGL_NO_SURFACE) die("cannot create EGL surface");
        eglMakeCurrent(egl_dpy, o->egl_surf, o->egl_surf, egl_ctx);
        eglSwapInterval(egl_dpy, 0); // pacing comes from frame callbacks, not from EGL
    } else if (bw != o->w || bh != o->h) {
        wl_egl_window_resize(o->egl_win, bw, bh, 0, 0);
        mesh_free(&o->mesh);
    }
    o->w = bw, o->h = bh;
    wl_surface_set_buffer_scale(o->surface, o->scale);
    struct wl_region *opaque = wl_compositor_create_region(compositor);
    wl_region_add(opaque, 0, 0, (int)w, (int)h);
    wl_surface_set_opaque_region(o->surface, opaque);
    wl_region_destroy(opaque);
    if (!o->frame_cb) render(o, now()); // first frame; later ones follow frame callbacks
}

static void output_destroy(struct output *o);

static void layer_closed(void *data, struct zwlr_layer_surface_v1 *ls) {
    (void)ls;
    output_destroy(data);
}
static const struct zwlr_layer_surface_v1_listener layer_listener = {
    .configure = layer_configure, .closed = layer_closed};

static void output_surface(struct output *o) {
    o->surface = wl_compositor_create_surface(compositor);
    struct wl_region *empty = wl_compositor_create_region(compositor); // clicks go to the desktop
    wl_surface_set_input_region(o->surface, empty);
    wl_region_destroy(empty);
    o->layer = zwlr_layer_shell_v1_get_layer_surface(layer_shell, o->surface, o->wl,
                                                    ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND, "livewall");
    zwlr_layer_surface_v1_set_anchor(o->layer, ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM |
                                                   ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    zwlr_layer_surface_v1_set_exclusive_zone(o->layer, -1);
    zwlr_layer_surface_v1_add_listener(o->layer, &layer_listener, o);
    wl_surface_commit(o->surface);
}

static void output_destroy(struct output *o) {
    if (o->frame_cb) wl_callback_destroy(o->frame_cb);
    if (o->egl_surf) {
        eglMakeCurrent(egl_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, egl_ctx);
        eglDestroySurface(egl_dpy, o->egl_surf);
    }
    if (o->egl_win) wl_egl_window_destroy(o->egl_win);
    if (o->layer) zwlr_layer_surface_v1_destroy(o->layer);
    if (o->surface) wl_surface_destroy(o->surface);
    if (o->wl) wl_output_release(o->wl);
    mesh_free(&o->mesh);
    wl_list_remove(&o->link);
    free(o);
}

static void out_geometry(void *d, struct wl_output *w, int32_t x, int32_t y, int32_t pw, int32_t ph, int32_t sp,
                         const char *mk, const char *md, int32_t tr) {
    (void)d; (void)w; (void)x; (void)y; (void)pw; (void)ph; (void)sp; (void)mk; (void)md; (void)tr;
}
static void out_mode(void *d, struct wl_output *w, uint32_t f, int32_t wd, int32_t h, int32_t r) {
    (void)d; (void)w; (void)f; (void)wd; (void)h; (void)r;
}
static void out_scale(void *data, struct wl_output *w, int32_t factor) {
    (void)w;
    ((struct output *)data)->scale = factor > 0 ? factor : 1;
}
static void out_done(void *data, struct wl_output *w) {
    (void)w;
    struct output *o = data;
    if (!o->surface && layer_shell) output_surface(o);
}
static void out_name(void *d, struct wl_output *w, const char *n) { (void)d; (void)w; (void)n; }
static void out_desc(void *d, struct wl_output *w, const char *n) { (void)d; (void)w; (void)n; }
static const struct wl_output_listener output_listener = {
    .geometry = out_geometry, .mode = out_mode, .done = out_done, .scale = out_scale,
    .name = out_name, .description = out_desc};

static void reg_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver) {
    (void)data;
    if (!strcmp(iface, wl_compositor_interface.name)) {
        compositor = wl_registry_bind(reg, name, &wl_compositor_interface, ver < 4 ? ver : 4);
    } else if (!strcmp(iface, zwlr_layer_shell_v1_interface.name)) {
        layer_shell = wl_registry_bind(reg, name, &zwlr_layer_shell_v1_interface, ver < 4 ? ver : 4);
    } else if (!strcmp(iface, wl_output_interface.name)) {
        if (ver < 3) return; // need release and scale
        struct output *o = calloc(1, sizeof *o);
        o->name = name;
        o->scale = 1;
        o->wl = wl_registry_bind(reg, name, &wl_output_interface, ver < 4 ? ver : 4);
        wl_output_add_listener(o->wl, &output_listener, o);
        wl_list_insert(&outputs, &o->link);
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data; (void)reg;
    struct output *o, *tmp;
    wl_list_for_each_safe(o, tmp, &outputs, link) if (o->name == name) output_destroy(o);
}
static const struct wl_registry_listener registry_listener = {.global = reg_global, .global_remove = reg_remove};

/* --------------------------------------------------------------------- main */

static void egl_init(void) {
    egl_dpy = eglGetPlatformDisplay(EGL_PLATFORM_WAYLAND_KHR, display, NULL);
    if (egl_dpy == EGL_NO_DISPLAY || !eglInitialize(egl_dpy, NULL, NULL)) die("cannot initialise EGL");
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLint n = 0;
    EGLint msaa[] = {EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
                     EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 0,
                     EGL_SAMPLE_BUFFERS, 1, EGL_SAMPLES, 4, EGL_NONE};
    if (!eglChooseConfig(egl_dpy, msaa, &egl_cfg, 1, &n) || n < 1) {
        msaa[12] = EGL_NONE; // retry without multisampling
        if (!eglChooseConfig(egl_dpy, msaa, &egl_cfg, 1, &n) || n < 1) die("no suitable EGL config");
    }
    EGLint ctx_attr[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_NONE};
    egl_ctx = eglCreateContext(egl_dpy, egl_cfg, EGL_NO_CONTEXT, ctx_attr);
    if (egl_ctx == EGL_NO_CONTEXT) die("cannot create a GLES 3 context");
    if (!eglMakeCurrent(egl_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, egl_ctx)) die("EGL surfaceless context not supported");

    prog_mesh = make_prog(MESH_VS, (const char *[]){MESH_FS}, 1);
    if (style == CONTOUR) prog_full = make_prog(FULL_VS, (const char *[]){GLSL_HEAD, NOISE, CONTOUR_FS}, 3);
    if (style == VORONOI) prog_full = make_prog(FULL_VS, (const char *[]){GLSL_HEAD, VORONOI_FS}, 2);
    glGenVertexArrays(1, &vao_empty);
    glGenVertexArrays(1, &vao_mesh);
    glGenBuffers(1, &vbo_mesh);
    glBindVertexArray(vao_mesh);
    glBindBuffer(GL_ARRAY_BUFFER, vbo_mesh);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 5 * sizeof(float), (void *)0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, 5 * sizeof(float), (void *)(2 * sizeof(float)));
    glBindVertexArray(0);
}

int main(int argc, char **argv) {
    // block the signals before EGL starts threads, so only signalfd sees them
    sigset_t sigs;
    sigemptyset(&sigs);
    sigaddset(&sigs, SIGUSR1);
    sigaddset(&sigs, SIGTERM);
    sigaddset(&sigs, SIGINT);
    sigaddset(&sigs, SIGHUP);
    sigprocmask(SIG_BLOCK, &sigs, NULL);
    int sig_fd = signalfd(-1, &sigs, SFD_CLOEXEC);

    load_config();
    if (argc > 1) {
        if (!strcmp(argv[1], "-h") || !strcmp(argv[1], "--help")) {
            puts("usage: livewall [delaunay|voronoi|contour]\n"
                 "Animated wallpaper. Without an argument, picks a style at random from the\n"
                 "config's styles. SIGUSR1 reloads the theme colours.");
            return 0;
        }
        if ((style = style_index(argv[1])) < 0) die("unknown style");
    } else {
        int pool[NSTYLES], n = 0;
        for (int i = 0; i < NSTYLES; i++) if (enabled[i]) pool[n++] = i;
        style = pool[(int)(rnd() * n)];
    }
    accent = accent_cfg >= 0 ? accent_cfg : rnd() < .5 ? ACCENT : ACCENT2;
    seed[0] = (float)(rnd() * 97), seed[1] = (float)(rnd() * 97);
    band_angle = (10 + rnd() * 70 + (rnd() < .5 ? 90 : 0)) * M_PI / 180;
    load_palette();
    memcpy(pal_old, pal_new, sizeof pal_old);
    fprintf(stderr, "livewall: %s, %s, %.0f fps\n", STYLE_NAMES[style], SLOT_NAMES[accent], fps);

    display = wl_display_connect(NULL);
    if (!display) die("cannot connect to the Wayland display");
    wl_list_init(&outputs);
    struct wl_registry *reg = wl_display_get_registry(display);
    wl_registry_add_listener(reg, &registry_listener, NULL);
    wl_display_roundtrip(display); // globals
    if (!compositor || !layer_shell) die("the compositor has no wlr-layer-shell");
    egl_init();
    t_start = now();
    timer_fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
    wl_display_roundtrip(display); // output events: creates the surfaces

    struct pollfd fds[3] = {{wl_display_get_fd(display), POLLIN, 0}, {timer_fd, POLLIN, 0}, {sig_fd, POLLIN, 0}};
    for (;;) {
        while (wl_display_prepare_read(display) != 0) wl_display_dispatch_pending(display);
        if (wl_display_flush(display) < 0 && errno != EAGAIN) break;
        if (poll(fds, 3, -1) < 0) {
            wl_display_cancel_read(display);
            if (errno == EINTR) continue;
            break;
        }
        if (fds[0].revents & POLLIN) {
            if (wl_display_read_events(display) < 0) break;
        } else wl_display_cancel_read(display);
        if (fds[0].revents & (POLLERR | POLLHUP)) break;
        if (wl_display_dispatch_pending(display) < 0) break;
        if (fds[1].revents & POLLIN) on_timer();
        if (fds[2].revents & POLLIN) {
            struct signalfd_siginfo si;
            if (read(sig_fd, &si, sizeof si) != sizeof si) continue;
            if (si.ssi_signo != SIGUSR1) break;
            double t = now(); // new theme: fade from what is on screen now
            current_palette(pal_old, t);
            load_palette();
            fade_start = t;
        }
    }
    struct output *o, *tmp;
    wl_list_for_each_safe(o, tmp, &outputs, link) output_destroy(o);
    wl_display_disconnect(display);
    return 0;
}
