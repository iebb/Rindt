package arcl

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"sort"
)

var RequestPreamble = [...]byte{0, 0, 1, 0, 0}

type Encoder struct {
	bytes.Buffer
}

func (e *Encoder) Uint16(value uint16) {
	var data [2]byte
	binary.BigEndian.PutUint16(data[:], value)
	e.Write(data[:])
}

func (e *Encoder) Uint32(value uint32) {
	var data [4]byte
	binary.BigEndian.PutUint32(data[:], value)
	e.Write(data[:])
}

func (e *Encoder) Uint64(value uint64) {
	var data [8]byte
	binary.BigEndian.PutUint64(data[:], value)
	e.Write(data[:])
}

func (e *Encoder) String(value string) error {
	if uint64(len(value)) > uint64(^uint32(0)) {
		return errors.New("ARCL string is too large")
	}
	e.Uint32(uint32(len(value)))
	e.WriteString(value)
	return nil
}

func (e *Encoder) StringMap(values map[string]string, order []string) error {
	if len(values) > int(^uint32(0)) {
		return errors.New("ARCL map has too many entries")
	}
	if order == nil {
		order = make([]string, 0, len(values))
		for key := range values {
			order = append(order, key)
		}
		sort.Strings(order)
	}
	if len(order) != len(values) {
		return errors.New("ARCL map order does not cover every entry")
	}
	e.Uint32(uint32(len(order)))
	seen := make(map[string]struct{}, len(order))
	for _, key := range order {
		value, ok := values[key]
		if !ok {
			return fmt.Errorf("ARCL map order contains unknown key %q", key)
		}
		if _, ok := seen[key]; ok {
			return fmt.Errorf("ARCL map order repeats key %q", key)
		}
		seen[key] = struct{}{}
		if err := e.String(key); err != nil {
			return err
		}
		if err := e.String(value); err != nil {
			return err
		}
	}
	return nil
}

type Decoder struct {
	reader *bytes.Reader
}

func NewDecoder(data []byte) *Decoder {
	return &Decoder{reader: bytes.NewReader(data)}
}

func (d *Decoder) Remaining() int {
	return d.reader.Len()
}

func (d *Decoder) Byte() (byte, error) {
	return d.reader.ReadByte()
}

func (d *Decoder) Bool() (bool, error) {
	value, err := d.Byte()
	if err != nil {
		return false, err
	}
	switch value {
	case 0:
		return false, nil
	case 1:
		return true, nil
	default:
		return false, fmt.Errorf("invalid ARCL bool %d", value)
	}
}

func (d *Decoder) Uint16() (uint16, error) {
	var data [2]byte
	if _, err := io.ReadFull(d.reader, data[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint16(data[:]), nil
}

func (d *Decoder) Uint32() (uint32, error) {
	var data [4]byte
	if _, err := io.ReadFull(d.reader, data[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint32(data[:]), nil
}

func (d *Decoder) Uint64() (uint64, error) {
	var data [8]byte
	if _, err := io.ReadFull(d.reader, data[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint64(data[:]), nil
}

func (d *Decoder) Bytes(size uint32) ([]byte, error) {
	if uint64(size) > uint64(d.reader.Len()) {
		return nil, io.ErrUnexpectedEOF
	}
	data := make([]byte, size)
	if _, err := io.ReadFull(d.reader, data); err != nil {
		return nil, err
	}
	return data, nil
}

func (d *Decoder) String() (string, error) {
	size, err := d.Uint32()
	if err != nil {
		return "", err
	}
	if uint64(size) > uint64(d.reader.Len()) {
		return "", io.ErrUnexpectedEOF
	}
	data := make([]byte, size)
	if _, err := io.ReadFull(d.reader, data); err != nil {
		return "", err
	}
	return string(data), nil
}

func (d *Decoder) StringMap() (map[string]string, []string, error) {
	count, err := d.Uint32()
	if err != nil {
		return nil, nil, err
	}
	values := make(map[string]string, count)
	order := make([]string, 0, count)
	for range count {
		key, err := d.String()
		if err != nil {
			return nil, nil, err
		}
		if _, exists := values[key]; exists {
			return nil, nil, fmt.Errorf("duplicate ARCL map key %q", key)
		}
		value, err := d.String()
		if err != nil {
			return nil, nil, err
		}
		values[key] = value
		order = append(order, key)
	}
	return values, order, nil
}

func DecodeRequestPreamble(d *Decoder) error {
	for index, expected := range RequestPreamble {
		value, err := d.Byte()
		if err != nil {
			return err
		}
		if value != expected {
			return fmt.Errorf("invalid ARCL request preamble at byte %d", index)
		}
	}
	return nil
}
