package main

import (
	"encoding/binary"
	"math"
	"testing"
)

func TestDTMFToneFrequenciesAndPause(t *testing.T) {
	pcm := dtmfPCM("5")
	if len(pcm) != 3200 {
		t.Fatalf("tone length %d", len(pcm))
	}
	energy := func(frequency float64) float64 {
		var re, im float64
		for i := 0; i < 1280; i++ {
			value := float64(int16(binary.LittleEndian.Uint16(pcm[2*i:])))
			phase := 2 * math.Pi * frequency * float64(i) / 8000
			re += value * math.Cos(phase)
			im += value * math.Sin(phase)
		}
		return math.Hypot(re, im)
	}
	if energy(770) < 1e6 || energy(1336) < 1e6 || energy(697) > 1e5 {
		t.Fatal("digit 5 must contain 770 and 1336 Hz")
	}
	for _, value := range pcm[2560:] {
		if value != 0 {
			t.Fatal("tone must end with silence")
		}
	}
	for _, digit := range []string{"", "12", "x"} {
		if dtmfPCM(digit) != nil {
			t.Fatal("accepted invalid key")
		}
	}
}
