// The on-device engine: mlx-serve compiled for iOS (libmlxserve.a), with the Idol plugin.
// See engine/build_engine.command.
#include <stdint.h>

/// Boots the in-process HTTP server on host:port and blocks for its lifetime. Call on a dedicated thread.
int mlxserve_start(const char *models_dir, const char *host, uint16_t port, uint32_t ctx_size, uint32_t max_resident);
const char *mlxserve_version(void);
