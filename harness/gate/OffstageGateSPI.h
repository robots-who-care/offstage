// OffstageGateSPI.h
//
// The gate's bridging header. All SPI declarations live in the shared header
// under harness/lib/spi (read-only); add gate-local declarations below if needed.
// Every call site goes through SPIGate (Sources/SPIGate.swift).
#import "../lib/spi/OffstageSPI.h"
