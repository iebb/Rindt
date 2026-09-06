package arcl

import (
	"encoding/binary"
	"os"
)

func DecodePCMA(alaw []byte) []byte {
	pcm := make([]byte, len(alaw)*2)
	for i, value := range alaw {
		sample := alawToLinear(value)
		binary.LittleEndian.PutUint16(pcm[i*2:], uint16(sample))
	}
	return pcm
}

func alawToLinear(value byte) int16 {
	value ^= 0x55
	t := int(value&0x0f) << 4
	seg := (value & 0x70) >> 4
	switch {
	case seg == 0:
		t += 8
	case seg == 1:
		t += 0x108
	default:
		t += 0x108
		t <<= seg - 1
	}
	if value&0x80 != 0 {
		return int16(t)
	}
	return int16(-t)
}

func linearToALaw(sample int16) byte {
	pcm := int(sample)
	mask := 0xd5
	if pcm < 0 {
		mask = 0x55
		pcm = -pcm - 1
	}
	if pcm > 32635 {
		pcm = 32635
	}
	segment := 0
	for _, limit := range []int{0xff, 0x1ff, 0x3ff, 0x7ff, 0xfff, 0x1fff, 0x3fff, 0x7fff} {
		if pcm <= limit {
			break
		}
		segment++
	}
	if segment >= 8 {
		return byte(0x7f ^ mask)
	}
	encoded := segment << 4
	if segment < 2 {
		encoded |= pcm >> 4 & 0x0f
	} else {
		encoded |= pcm >> (segment + 3) & 0x0f
	}
	return byte(encoded ^ mask)
}

func WriteWAV(path string, pcm16 []byte, sampleRate int) error {
	file, err := os.Create(path)
	if err != nil {
		return err
	}
	defer file.Close()
	var header [44]byte
	copy(header[0:], []byte("RIFF"))
	binary.LittleEndian.PutUint32(header[4:], uint32(36+len(pcm16)))
	copy(header[8:], []byte("WAVEfmt "))
	binary.LittleEndian.PutUint32(header[16:], 16)
	binary.LittleEndian.PutUint16(header[20:], 1)
	binary.LittleEndian.PutUint16(header[22:], 1)
	binary.LittleEndian.PutUint32(header[24:], uint32(sampleRate))
	binary.LittleEndian.PutUint32(header[28:], uint32(sampleRate*2))
	binary.LittleEndian.PutUint16(header[32:], 2)
	binary.LittleEndian.PutUint16(header[34:], 16)
	copy(header[36:], []byte("data"))
	binary.LittleEndian.PutUint32(header[40:], uint32(len(pcm16)))
	if _, err := file.Write(header[:]); err != nil {
		return err
	}
	_, err = file.Write(pcm16)
	return err
}

func Energy(pcm16 []byte) int {
	var total int
	for i := 0; i+1 < len(pcm16); i += 2 {
		sample := int(int16(binary.LittleEndian.Uint16(pcm16[i:])))
		if sample < 0 {
			sample = -sample
		}
		total += sample
	}
	return total
}
