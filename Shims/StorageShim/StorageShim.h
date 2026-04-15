#pragma once
// StorageShim.h
// Include this instead of 4J_Storage.h when building with the storage shim.
// Provides the same C4JStorage interface backed by flat-file I/O.

#include "..\..\source\Minecraft.Client\Xbox\4JLibs\inc\4J_Storage.h"
// The full C4JStorage implementation is in StorageShim.cpp.
// No additional declarations needed — the class definition is in 4J_Storage.h.
