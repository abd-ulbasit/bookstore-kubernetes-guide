package main

// Deliberate compile error for a CI probe. Never merge.
func probeBreak() { var x int = "not an int"; _ = x }
