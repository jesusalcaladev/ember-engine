/* Windows-only: msvcrt has _aligned_malloc but no C11 aligned_alloc under
 * that name in the import library zig links. Box2D's counting allocator
 * calls aligned_alloc(alignment, size); _aligned_malloc(size, alignment)
 * is the same allocation (alignment must be a power of two multiple of
 * sizeof(void*) — the Zig caller already rounds up to >= 16).
 */
#if defined(_WIN32)
#include <malloc.h>
#include <stddef.h>

void* aligned_alloc(size_t alignment, size_t size)
{
    return _aligned_malloc(size, alignment);
}
#endif
