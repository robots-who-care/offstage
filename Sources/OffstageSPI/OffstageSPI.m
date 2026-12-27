// Compiles the vendored SPI header as Objective-C, so a declaration that does not parse fails
// the build here, at the header, rather than in a Swift importer error far away. The target
// has no other code: every use of these declarations lives in the SPIGuard target.
#import "OffstageSPI.h"
