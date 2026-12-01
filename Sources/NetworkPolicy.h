#pragma once

// Exact auth host observed in the supplied binary and device HTTP capture.
// Only NSURLSession data-task factories are intercepted; this is not a firewall.
namespace iris_network_policy {
#ifdef IRIS_COMPANION_TESTING
inline constexpr const char *kAuthHost = "127.0.0.1";
#else
inline constexpr const char *kAuthHost = "authapi.eintim.dev";
#endif
inline constexpr const char *kFactories[] = {
    "dataTaskWithRequest:completionHandler:", "dataTaskWithURL:completionHandler:",
    "dataTaskWithRequest:", "dataTaskWithURL:"
};
}
