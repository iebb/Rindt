package arcl

import (
	"encoding/binary"
	"errors"
)

const (
	stcpDataPing        byte = 2
	stcpDataKeyExchange byte = 5
	stcpDataPong        byte = 0x0e
)

const (
	stcpDataContinuation = 3
	stcpFragmented       = 0x20
	stcpMaxFragmentSize  = 0x3ffe
	stcpMaxPayloadSize   = 0x04000000
)

type stcpCipher struct {
	offset  uint32
	counter uint32
	state   uint32
	block   [16]byte
}

func newSTCPCipher(seed uint32) stcpCipher {
	return stcpCipher{counter: seed, state: seed}
}

func (c *stcpCipher) XORKeyStream(data []byte) {
	for len(data) > 0 {
		index := int(c.offset & 0xf)
		if index == 0 {
			c.generateBlock()
		}
		size := min(len(c.block)-index, len(data))
		for i := range size {
			data[i] ^= c.block[index+i]
		}
		c.offset += uint32(size)
		data = data[size:]
	}
}

func (c *stcpCipher) generateBlock() {
	word0 := c.state + 0x3249a234
	word1 := word0 * c.counter
	c.counter += 0x10923487
	word2 := word1 ^ word1<<16
	c.state = word2 ^ (c.counter + c.offset>>4)
	binary.BigEndian.PutUint32(c.block[0:4], word0)
	binary.BigEndian.PutUint32(c.block[4:8], word1)
	binary.BigEndian.PutUint32(c.block[8:12], word2)
	binary.BigEndian.PutUint32(c.block[12:16], c.state)
}

type stcpRecordEncoder struct {
	seed    uint32
	started bool
	cipher  stcpCipher
}

func newSTCPRecordEncoder(seed uint32) *stcpRecordEncoder {
	return &stcpRecordEncoder{seed: seed, cipher: newSTCPCipher(seed)}
}

func (e *stcpRecordEncoder) Encode(fragment []byte) ([]byte, error) {
	if len(fragment) == 0 {
		return nil, errors.New("empty STCP fragment")
	}
	if fragment[0] == stcpDataKeyExchange {
		return frameSTCPRecord(fragment), nil
	}
	extra := 0
	if !e.started {
		extra = 4
	}
	record := make([]byte, 1+extra+len(fragment)-1)
	record[0] = fragment[0]
	payloadOffset := 1
	if !e.started {
		binary.BigEndian.PutUint32(record[1:5], e.seed)
		payloadOffset = 5
		e.started = true
	}
	copy(record[payloadOffset:], fragment[1:])
	e.cipher.XORKeyStream(record[payloadOffset:])
	return frameSTCPRecord(record), nil
}

func frameSTCPRecord(record []byte) []byte {
	framed := make([]byte, 6, 6+len(record))
	binary.BigEndian.PutUint32(framed[:4], uint32(len(record)+2))
	framed[4], framed[5] = 0xff, 0xff
	return append(framed, record...)
}

func fragmentSTCPPayload(dataType byte, payload []byte) ([][]byte, error) {
	if len(payload) > stcpMaxPayloadSize {
		return nil, errors.New("STCP payload exceeds maximum size")
	}
	if len(payload) <= stcpMaxFragmentSize {
		return [][]byte{append([]byte{dataType}, payload...)}, nil
	}
	data := make([]byte, 4+len(payload))
	binary.BigEndian.PutUint32(data[:4], uint32(len(payload)))
	copy(data[4:], payload)
	fragments := make([][]byte, 0, (len(data)+stcpMaxFragmentSize-1)/stcpMaxFragmentSize)
	first := true
	for len(data) > 0 {
		size := min(len(data), stcpMaxFragmentSize)
		if len(data) > stcpMaxFragmentSize && len(data) < 2*stcpMaxFragmentSize {
			size = len(data) / 2
		}
		fragmentType := byte(stcpDataContinuation)
		if first {
			fragmentType = dataType | stcpFragmented
			first = false
		}
		fragment := make([]byte, 1+size)
		fragment[0] = fragmentType
		copy(fragment[1:], data[:size])
		fragments = append(fragments, fragment)
		data = data[size:]
	}
	return fragments, nil
}

type stcpFragmentAssembler struct {
	dataType byte
	expected int
	payload  []byte
}

func (a *stcpFragmentAssembler) Accept(fragment []byte) (byte, []byte, bool, error) {
	if len(fragment) == 0 {
		return 0, nil, false, errors.New("empty STCP fragment")
	}
	dataType := fragment[0]
	body := fragment[1:]
	if dataType&0x0f == stcpDataContinuation {
		if a.expected == 0 {
			return 0, nil, false, errors.New("unexpected STCP continuation fragment")
		}
		if len(body) > a.expected-len(a.payload) {
			a.reset()
			return 0, nil, false, errors.New("STCP fragmented payload exceeds declared size")
		}
		a.payload = append(a.payload, body...)
		if len(a.payload) != a.expected {
			return 0, nil, false, nil
		}
		assembledType := a.dataType & 0x1f
		payload := append([]byte(nil), a.payload...)
		a.reset()
		return assembledType, payload, true, nil
	}
	if a.expected != 0 {
		a.reset()
		return 0, nil, false, errors.New("STCP fragmented payload interrupted")
	}
	if dataType&stcpFragmented == 0 {
		return dataType & 0x1f, append([]byte(nil), body...), true, nil
	}
	if len(body) < 4 {
		return 0, nil, false, errors.New("truncated STCP fragmented payload length")
	}
	expected := int(binary.BigEndian.Uint32(body[:4]))
	body = body[4:]
	if expected == 0 || expected > stcpMaxPayloadSize {
		return 0, nil, false, errors.New("invalid STCP fragmented payload size")
	}
	if len(body) >= expected {
		return 0, nil, false, errors.New("invalid single-chunk STCP fragmented payload")
	}
	a.dataType = dataType
	a.expected = expected
	a.payload = append(a.payload[:0], body...)
	return 0, nil, false, nil
}

func (a *stcpFragmentAssembler) reset() {
	a.dataType = 0
	a.expected = 0
	a.payload = nil
}
