package arcl

import (
	"encoding/binary"
	"fmt"
)

const (
	CmdReceiveOnlineMessage = "recvOnlineMessage.MessageReceiver.Client"
	CmdMoreOfflineMessages  = "moreOfflineMessages.MessageReceiver.Client"
	CmdCheckAlive           = "checkAlive.ClientEx.Client"
	CmdNotifyCalls          = "notifyCalls.ClientEx.Client"
)

type OnlineMessage struct {
	Metadata      map[string]string
	MetadataOrder []string
	Body          string
	Stream        []byte
}

type OfflineMessage struct {
	Position uint64
	Message  OnlineMessage
}

type OfflineMessageBatch struct {
	Messages      []OfflineMessage
	HighWatermark uint64
	Context       map[string]string
	Server        map[string]string
}

func DecodeOnlineMessage(arguments []byte) (OnlineMessage, error) {
	d := NewDecoder(arguments)
	if err := DecodeRequestPreamble(d); err != nil {
		return OnlineMessage{}, err
	}
	message, err := decodeMessageStream(d)
	if err != nil {
		return OnlineMessage{}, err
	}
	if d.Remaining() != 0 {
		return OnlineMessage{}, fmt.Errorf("online message has %d trailing bytes", d.Remaining())
	}
	return message, nil
}

func DecodeOfflineMessages(data []byte) (OfflineMessageBatch, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil || version != 0 {
		return OfflineMessageBatch{}, fmt.Errorf("invalid offline response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return OfflineMessageBatch{}, err
	}
	if !ok {
		return OfflineMessageBatch{}, fmt.Errorf("offline message request rejected")
	}
	count, err := d.Uint32()
	if err != nil {
		return OfflineMessageBatch{}, err
	}
	batch := OfflineMessageBatch{Messages: make([]OfflineMessage, 0, count)}
	for range count {
		position, err := d.Uint64()
		if err != nil {
			return OfflineMessageBatch{}, err
		}
		length, err := d.Uint32()
		if err != nil {
			return OfflineMessageBatch{}, err
		}
		stream, err := d.Bytes(length)
		if err != nil {
			return OfflineMessageBatch{}, err
		}
		message, err := decodeOfflineMessageStream(stream)
		if err != nil {
			hasPreamble := len(stream) >= len(RequestPreamble) && string(stream[:len(RequestPreamble)]) == string(RequestPreamble[:])
			return OfflineMessageBatch{}, fmt.Errorf("decode offline message at position %d (length=%d preamble=%t): %w", position, len(stream), hasPreamble, err)
		}
		batch.Messages = append(batch.Messages, OfflineMessage{Position: position, Message: message})
	}
	batch.HighWatermark, err = d.Uint64()
	if err != nil {
		return OfflineMessageBatch{}, err
	}
	batch.Context, _, err = d.StringMap()
	if err != nil {
		return OfflineMessageBatch{}, err
	}
	batch.Server, _, err = d.StringMap()
	if err != nil {
		return OfflineMessageBatch{}, err
	}
	if d.Remaining() != 0 {
		return OfflineMessageBatch{}, fmt.Errorf("offline response has %d trailing bytes", d.Remaining())
	}
	return batch, nil
}

func decodeOfflineMessageStream(stream []byte) (OnlineMessage, error) {
	message, err := decodeCompleteMessageStream(stream)
	if err == nil {
		return message, nil
	}
	directErr := err
	if len(stream) != 0 && stream[0] == 0 {
		message, err = decodeCompleteMessageStream(stream[1:])
		if err == nil {
			return message, nil
		}
		versionedErr := err
		if len(stream) >= 5 {
			tagLength := uint64(binary.BigEndian.Uint32(stream[1:5]))
			messageOffset := uint64(5) + tagLength
			if messageOffset <= uint64(len(stream)) {
				message, err = decodeCompleteMessageStream(stream[messageOffset:])
				if err == nil {
					return message, nil
				}
				taggedErr := err
				message, err = decodeCompleteTextMessage(stream[messageOffset:])
				if err == nil {
					return message, nil
				}
				return OnlineMessage{}, fmt.Errorf("direct format: %v; versioned format: %v; tagged format: %v; tagged text format: %w", directErr, versionedErr, taggedErr, err)
			}
		}
		return OnlineMessage{}, fmt.Errorf("direct format: %v; versioned format: %w", directErr, versionedErr)
	}
	return OnlineMessage{}, directErr
}

func decodeCompleteTextMessage(stream []byte) (OnlineMessage, error) {
	d := NewDecoder(stream)
	metadata, order, err := d.StringMap()
	if err != nil {
		return OnlineMessage{}, fmt.Errorf("metadata: %w", err)
	}
	body, err := d.String()
	if err != nil {
		return OnlineMessage{}, fmt.Errorf("body: %w", err)
	}
	if d.Remaining() != 0 {
		return OnlineMessage{}, fmt.Errorf("%d trailing bytes", d.Remaining())
	}
	return OnlineMessage{Metadata: metadata, MetadataOrder: order, Body: body}, nil
}

func decodeCompleteMessageStream(stream []byte) (OnlineMessage, error) {
	d := NewDecoder(stream)
	message, err := decodeMessageStream(d)
	if err != nil {
		return OnlineMessage{}, err
	}
	if d.Remaining() != 0 {
		return OnlineMessage{}, fmt.Errorf("%d trailing bytes", d.Remaining())
	}
	return message, nil
}

func DecodeMoreOfflineMessages(arguments []byte) (uint64, error) {
	d := NewDecoder(arguments)
	if err := DecodeRequestPreamble(d); err != nil {
		return 0, err
	}
	highWatermark, err := d.Uint64()
	if err != nil {
		return 0, err
	}
	if d.Remaining() != 0 {
		return 0, fmt.Errorf("more-offline notification has %d trailing bytes", d.Remaining())
	}
	return highWatermark, nil
}

func decodeMessageStream(d *Decoder) (OnlineMessage, error) {
	metadata, order, err := d.StringMap()
	if err != nil {
		return OnlineMessage{}, fmt.Errorf("metadata: %w", err)
	}
	body, err := d.String()
	if err != nil {
		return OnlineMessage{}, fmt.Errorf("body: %w", err)
	}
	streamLength, err := d.Uint32()
	if err != nil {
		return OnlineMessage{}, fmt.Errorf("stream length: %w", err)
	}
	stream, err := d.Bytes(streamLength)
	if err != nil {
		return OnlineMessage{}, fmt.Errorf("stream: %w", err)
	}
	return OnlineMessage{Metadata: metadata, MetadataOrder: order, Body: body, Stream: stream}, nil
}

func EncodeHandledResponse(handled bool) []byte {
	var e Encoder
	_ = e.WriteByte(0)
	_ = e.WriteByte(1)
	if handled {
		e.Uint32(1)
	} else {
		e.Uint32(0)
	}
	return e.Bytes()
}

func EncodeCheckAliveResponse() []byte {
	var e Encoder
	_ = e.WriteByte(0)
	_ = e.WriteByte(1)
	e.Uint32(180)
	e.Uint32(0)
	return e.Bytes()
}
