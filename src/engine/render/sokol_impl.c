/* Sokol implementation TU: compiled once per windowed binary (runtime,
 * editor, benches that link the engine whole), exactly like the miniaudio
 * and stb_image translation units. The `render` module itself only declares
 * the extern surface (via the translate-c `sokol_c` module), so headless
 * tests never pay for this file.
 *
 * Backend: desktop OpenGL 4.3 core (GLFW creates the context; sokol_gfx
 * drives it). Metal/D3D11 come with their own SOKOL_* defines when those
 * targets are built — the backend's shader sources are selected per
 * backend macro in backend_sokol.zig.
 */
#if defined(EMBER_SOKOL_D3D11)
#define SOKOL_D3D11
#else
#define SOKOL_GLCORE
#endif
#define SOKOL_IMPL
#include "sokol_gfx.h"

#if defined(__linux__)
#include <GL/gl.h>
#include <string.h>

/* Diagnostic: compile+link a VS/FS (or CS-only when vs is NULL) pair with
 * the raw GL compiler and copy the info log out. Used once at boot when a
 * sokol shader comes back invalid, so the failure names its line instead
 * of sokol's generic "shader compilation failed". Returns 1 on success. */
int ember_gl_check_program(const char* vs_src, const char* fs_src, char* logbuf, int logcap)
{
    GLuint prog = glCreateProgram();
    const char* srcs[2];
    int stages[2];
    int n = 0;
    if (vs_src) { srcs[n] = vs_src; stages[n] = GL_VERTEX_SHADER; n++; }
    if (fs_src) { srcs[n] = fs_src; stages[n] = (vs_src ? GL_FRAGMENT_SHADER : GL_COMPUTE_SHADER); n++; }
    for (int i = 0; i < n; i++) {
        GLuint sh = glCreateShader((GLenum)stages[i]);
        glShaderSource(sh, 1, &srcs[i], NULL);
        glCompileShader(sh);
        GLint ok = 0;
        glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
        if (!ok) {
            if (logbuf && logcap > 0) {
                glGetShaderInfoLog(sh, logcap - 1, NULL, logbuf);
                logbuf[logcap - 1] = 0;
            }
            glDeleteShader(sh);
            glDeleteProgram(prog);
            return 0;
        }
        glAttachShader(prog, sh);
        glDeleteShader(sh);
    }
    glLinkProgram(prog);
    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        if (logbuf && logcap > 0) {
            glGetProgramInfoLog(prog, logcap - 1, NULL, logbuf);
            logbuf[logcap - 1] = 0;
        }
        glDeleteProgram(prog);
        return 0;
    }
    glDeleteProgram(prog);
    return 1;
}

/* Framebuffer readback for `capture_frame` (PPM screenshots). sokol_gfx has
 * no readback API, so on the GL backend this reads the default framebuffer
 * GL_RGBA bottom-up rows; the Zig side flips when writing the PPM.
 * Returns 1 on success. */
int ember_sokol_read_framebuffer(int width, int height, unsigned char* out_rgba)
{
    if (!width || !height || !out_rgba) return 0;
    glFinish();
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, out_rgba);
    return glGetError() == GL_NO_ERROR;
}
#else
int ember_sokol_read_framebuffer(int width, int height, unsigned char* out_rgba)
{
    (void)width; (void)height; (void)out_rgba;
    return 0;
}
#endif
