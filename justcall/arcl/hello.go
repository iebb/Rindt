package arcl

import (
	"encoding/binary"
	"errors"
	"fmt"
)

const (
	HelloType          = 0x11
	HelloFlagClient    = 0x02
	HelloFlagPeer      = 0x0e
	DefaultHelloRouter = 0xffff
)

type Hello struct {
	ID     uint32
	Type   uint32
	Zero   [12]byte
	Router uint16
	Flag   byte
	Extra  []byte
}

func PathHeader(seq, src, dst, typ uint16, flag byte) Hello {
	return Hello{
		ID:     uint32(seq)<<16 | uint32(src),
		Type:   uint32(dst)<<16 | uint32(typ),
		Router: DefaultHelloRouter,
		Flag:   flag,
	}
}

func (h Hello) Seq() uint16         { return uint16(h.ID >> 16) }
func (h Hello) Source() uint16      { return uint16(h.ID) }
func (h Hello) Destination() uint16 { return uint16(h.Type >> 16) }
func (h Hello) MessageType() uint16 { return uint16(h.Type) }

func (h Hello) Marshal() []byte {
	out := make([]byte, 23+len(h.Extra))
	binary.BigEndian.PutUint32(out[0:4], h.ID)
	binary.BigEndian.PutUint32(out[4:8], h.Type)
	copy(out[8:20], h.Zero[:])
	binary.BigEndian.PutUint16(out[20:22], h.Router)
	out[22] = h.Flag
	copy(out[23:], h.Extra)
	return out
}

func ParseHello(data []byte) (Hello, error) {
	if len(data) < 23 {
		return Hello{}, fmt.Errorf("hello too short: %d", len(data))
	}
	var hello Hello
	hello.ID = binary.BigEndian.Uint32(data[0:4])
	hello.Type = binary.BigEndian.Uint32(data[4:8])
	copy(hello.Zero[:], data[8:20])
	hello.Router = binary.BigEndian.Uint16(data[20:22])
	hello.Flag = data[22]
	if len(data) > 23 {
		hello.Extra = append([]byte(nil), data[23:]...)
	}
	return hello, nil
}

func ParseLengthPrefixed(data []byte) ([]byte, error) {
	if len(data) < 4 {
		return nil, errors.New("missing length prefix")
	}
	n := int(binary.BigEndian.Uint32(data[:4]))
	if n < 0 || 4+n > len(data) {
		return nil, fmt.Errorf("length prefix %d exceeds %d", n, len(data))
	}
	return data[4 : 4+n], nil
}

func PrefixLength(data []byte) []byte {
	out := make([]byte, 4+len(data))
	binary.BigEndian.PutUint32(out[:4], uint32(len(data)))
	copy(out[4:], data)
	return out
}
