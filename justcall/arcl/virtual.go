package arcl

import (
	"encoding/binary"
	"errors"
	"fmt"
)

const VirtualPacketNormal = 1

// Type10Header is the compact path header used after clientConnect2.
type Type10Header struct {
	Sequence   uint16
	Timestamp  uint16
	Fragment   uint16
	Channel    uint8
	Kind       uint8
	PacketType uint8
}

func (h Type10Header) Marshal() []byte {
	out := make([]byte, 8)
	binary.BigEndian.PutUint16(out[0:2], h.Sequence)
	binary.BigEndian.PutUint16(out[2:4], h.Timestamp)
	binary.BigEndian.PutUint16(out[4:6], h.Fragment)
	out[6] = h.Channel
	out[7] = h.Kind | h.PacketType<<4
	return out
}

func ParseType10Header(data []byte) (Type10Header, error) {
	if len(data) < 8 {
		return Type10Header{}, fmt.Errorf("type-0x10 header too short: %d", len(data))
	}
	return Type10Header{
		Sequence:   binary.BigEndian.Uint16(data[0:2]),
		Timestamp:  binary.BigEndian.Uint16(data[2:4]),
		Fragment:   binary.BigEndian.Uint16(data[4:6]),
		Channel:    data[6],
		Kind:       data[7] & 0x0f,
		PacketType: data[7] >> 4,
	}, nil
}

type RouterPathComponent struct {
	Flags   uint8
	Field08 uint16
	Field0C uint16
	Field10 uint32
	Field14 uint16
	Field18 uint16
	Field1C uint32
	Field20 uint16
}

func (c RouterPathComponent) marshal(out []byte) []byte {
	if c.Flags&1 != 0 {
		out = binary.BigEndian.AppendUint16(out, c.Field08)
		out = binary.BigEndian.AppendUint16(out, c.Field0C)
	}
	if c.Flags&2 != 0 {
		out = binary.BigEndian.AppendUint32(out, c.Field10)
		out = binary.BigEndian.AppendUint16(out, c.Field14)
	}
	if c.Flags&4 != 0 {
		out = binary.BigEndian.AppendUint16(out, c.Field18)
		out = binary.BigEndian.AppendUint32(out, c.Field1C)
	}
	return binary.BigEndian.AppendUint16(out, c.Field20)
}

func parseRouterPathComponent(data []byte, flags uint8) (RouterPathComponent, int, error) {
	c := RouterPathComponent{Flags: flags}
	offset := 0
	read16 := func() (uint16, error) {
		if len(data)-offset < 2 {
			return 0, errors.New("RouterPathI component is truncated")
		}
		value := binary.BigEndian.Uint16(data[offset : offset+2])
		offset += 2
		return value, nil
	}
	read32 := func() (uint32, error) {
		if len(data)-offset < 4 {
			return 0, errors.New("RouterPathI component is truncated")
		}
		value := binary.BigEndian.Uint32(data[offset : offset+4])
		offset += 4
		return value, nil
	}
	var err error
	if flags&1 != 0 {
		if c.Field08, err = read16(); err != nil {
			return RouterPathComponent{}, 0, err
		}
		if c.Field0C, err = read16(); err != nil {
			return RouterPathComponent{}, 0, err
		}
	}
	if flags&2 != 0 {
		if c.Field10, err = read32(); err != nil {
			return RouterPathComponent{}, 0, err
		}
		if c.Field14, err = read16(); err != nil {
			return RouterPathComponent{}, 0, err
		}
	}
	if flags&4 != 0 {
		if c.Field18, err = read16(); err != nil {
			return RouterPathComponent{}, 0, err
		}
		if c.Field1C, err = read32(); err != nil {
			return RouterPathComponent{}, 0, err
		}
	}
	if c.Field20, err = read16(); err != nil {
		return RouterPathComponent{}, 0, err
	}
	return c, offset, nil
}

// RouterPathHeader addresses a virtual connection inside a type-0x10 packet.
// Extension-bearing forms are intentionally rejected until their semantics are
// needed by the client.
type RouterPathHeader struct {
	PathID         uint32
	Control        uint8
	ComponentAByte uint8
	ComponentBByte uint8
	Extra          []uint16
	ComponentA     RouterPathComponent
	ComponentB     RouterPathComponent
}

func (h RouterPathHeader) Marshal() ([]byte, error) {
	if len(h.Extra) > 3 {
		return nil, fmt.Errorf("RouterPathI has too many extra values: %d", len(h.Extra))
	}
	if h.ComponentA.Flags > 7 || h.ComponentB.Flags > 7 {
		return nil, errors.New("RouterPathI component flags exceed three bits")
	}
	out := make([]byte, 0, 32)
	out = binary.BigEndian.AppendUint32(out, h.PathID)
	out = append(out, h.Control, uint8(len(h.Extra))|h.ComponentA.Flags<<2|h.ComponentB.Flags<<5)
	out = append(out, h.ComponentAByte, h.ComponentBByte)
	for _, value := range h.Extra {
		out = binary.BigEndian.AppendUint16(out, value)
	}
	out = h.ComponentA.marshal(out)
	out = h.ComponentB.marshal(out)
	return out, nil
}

func ParseRouterPathHeader(data []byte) (RouterPathHeader, int, error) {
	if len(data) < 8 {
		return RouterPathHeader{}, 0, fmt.Errorf("RouterPathI header too short: %d", len(data))
	}
	descriptor := data[5]
	h := RouterPathHeader{
		PathID:         binary.BigEndian.Uint32(data[:4]),
		Control:        data[4],
		ComponentAByte: data[6],
		ComponentBByte: data[7],
	}
	offset := 8
	for range int(descriptor & 3) {
		if len(data)-offset < 2 {
			return RouterPathHeader{}, 0, errors.New("RouterPathI extra values are truncated")
		}
		h.Extra = append(h.Extra, binary.BigEndian.Uint16(data[offset:offset+2]))
		offset += 2
	}
	var consumed int
	var err error
	h.ComponentA, consumed, err = parseRouterPathComponent(data[offset:], descriptor>>2&7)
	if err != nil {
		return RouterPathHeader{}, 0, err
	}
	offset += consumed
	h.ComponentB, consumed, err = parseRouterPathComponent(data[offset:], descriptor>>5&7)
	if err != nil {
		return RouterPathHeader{}, 0, err
	}
	offset += consumed
	if h.Control&0xe0 != 0 {
		return RouterPathHeader{}, 0, fmt.Errorf("unsupported RouterPathI control flags %#02x", h.Control)
	}
	return h, offset, nil
}

type ReliableHeader struct {
	Session      uint16
	Transmission uint16
	Control      uint8
	AckCursor1   uint16
	AckCursor2   uint16
	AckImplicit  bool
	AckMask      []byte
}

func (h ReliableHeader) Marshal() ([]byte, error) {
	if len(h.AckMask) > 0x7f {
		return nil, fmt.Errorf("reliable ACK mask is too long: %d", len(h.AckMask))
	}
	out := make([]byte, 10+len(h.AckMask))
	binary.BigEndian.PutUint16(out[0:2], h.Session)
	binary.BigEndian.PutUint16(out[2:4], h.Transmission)
	out[4] = h.Control
	out[5] = byte(len(h.AckMask))
	if h.AckImplicit {
		out[5] |= 0x80
	}
	binary.BigEndian.PutUint16(out[6:8], h.AckCursor1)
	binary.BigEndian.PutUint16(out[8:10], h.AckCursor2)
	copy(out[10:], h.AckMask)
	return out, nil
}

func ParseReliableHeader(data []byte) (ReliableHeader, int, error) {
	if len(data) < 10 {
		return ReliableHeader{}, 0, fmt.Errorf("reliable header too short: %d", len(data))
	}
	descriptor := data[5]
	length := int(descriptor & 0x7f)
	if len(data) < 10+length {
		return ReliableHeader{}, 0, fmt.Errorf(
			"reliable ACK mask is truncated (control=%02x descriptor=%02x available=%d)",
			data[4], descriptor, len(data)-10,
		)
	}
	h := ReliableHeader{
		Session:      binary.BigEndian.Uint16(data[0:2]),
		Transmission: binary.BigEndian.Uint16(data[2:4]),
		Control:      data[4],
		AckCursor1:   binary.BigEndian.Uint16(data[6:8]),
		AckCursor2:   binary.BigEndian.Uint16(data[8:10]),
		AckImplicit:  descriptor&0x80 != 0,
		AckMask:      append([]byte(nil), data[10:10+length]...),
	}
	return h, 10 + length, nil
}

type virtualStreamCipher struct {
	offset uint32
	word1  uint32
	word2  uint32
	block  [16]byte
}

func newVirtualStreamCipher(seed uint32) virtualStreamCipher {
	return virtualStreamCipher{word1: seed, word2: seed}
}

func (c *virtualStreamCipher) xor(data []byte) {
	for index := range data {
		if c.offset&15 == 0 {
			value := c.word2 + 0x3249a234
			product := value * c.word1
			c.word1 += 0x10923487
			mixed := product ^ product<<16
			c.word2 = mixed ^ (c.word1 + c.offset>>4)
			binary.BigEndian.PutUint32(c.block[0:4], value)
			binary.BigEndian.PutUint32(c.block[4:8], product)
			binary.BigEndian.PutUint32(c.block[8:12], mixed)
			binary.BigEndian.PutUint32(c.block[12:16], c.word2)
		}
		data[index] ^= c.block[c.offset&15]
		c.offset++
	}
}

// VirtualPacketCipher leaves the packet's first byte clear. Its first packet
// also carries the clear 32-bit seed immediately after that byte.
type VirtualPacketCipher struct {
	seed        uint32
	initialized bool
	stream      virtualStreamCipher
}

func NewVirtualPacketCipher(seed uint32) *VirtualPacketCipher {
	return &VirtualPacketCipher{seed: seed, stream: newVirtualStreamCipher(seed)}
}

func (c *VirtualPacketCipher) Encrypt(packet []byte) ([]byte, error) {
	if len(packet) == 0 {
		return nil, errors.New("cannot encrypt an empty virtual packet")
	}
	if !c.initialized {
		out := make([]byte, len(packet)+4)
		out[0] = packet[0]
		binary.BigEndian.PutUint32(out[1:5], c.seed)
		copy(out[5:], packet[1:])
		c.stream.xor(out[5:])
		c.initialized = true
		return out, nil
	}
	out := append([]byte(nil), packet...)
	c.stream.xor(out[1:])
	return out, nil
}

// VirtualPacketDecipher initializes from the clear seed in the first packet
// and then keeps stream state across subsequent packets.
type VirtualPacketDecipher struct {
	initialized bool
	stream      virtualStreamCipher
}

func (c *VirtualPacketDecipher) Decrypt(packet []byte) ([]byte, error) {
	if len(packet) == 0 {
		return nil, errors.New("cannot decrypt an empty virtual packet")
	}
	if !c.initialized {
		if len(packet) < 5 {
			return nil, errors.New("first virtual packet does not contain a seed")
		}
		c.stream = newVirtualStreamCipher(binary.BigEndian.Uint32(packet[1:5]))
		out := make([]byte, len(packet)-4)
		out[0] = packet[0]
		copy(out[1:], packet[5:])
		c.stream.xor(out[1:])
		c.initialized = true
		return out, nil
	}
	out := append([]byte(nil), packet...)
	c.stream.xor(out[1:])
	return out, nil
}
