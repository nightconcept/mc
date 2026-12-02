/* Test runner entry point for `mc test`: compiled alongside each test file
 * so the registry and main() from <mc/test.h> exist exactly once. */
#define MC_TEST_MAIN
#include <mc/test.h>
