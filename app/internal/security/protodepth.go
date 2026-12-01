package security

import (
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/reflect/protoreflect"
)

// CheckProtoDepth to odpowiednik CheckJSON dla gRPC: odrzuca wiadomość zagnieżdżoną głębiej niż maxDepth
// (wiadomość najwyższego poziomu ma głębokość 1, tak jak obiekt najwyższego poziomu w JSON).
// Liczone są pola znane ze schematu oraz pola nieznane: bajty pola length-delimited (lub grupy), które
// w całości dają się sparsować jako format wire, traktowane są jak zagnieżdżona wiadomość (jak
// `protoc --decode_raw`). Dzięki temu, jak w REST (pole "x" spoza schematu), liczy się cały ładunek,
// a nie tylko pola przewidziane w schemacie.
func CheckProtoDepth(m protoreflect.Message, maxDepth int) error {
	if msgTooDeep(m, 1, maxDepth) {
		return ErrTooComplex
	}
	return nil
}

func msgTooDeep(m protoreflect.Message, depth, max int) bool {
	if depth > max {
		return true
	}
	deep := false
	m.Range(func(fd protoreflect.FieldDescriptor, v protoreflect.Value) bool {
		switch {
		case fd.IsMap():
			if fd.MapValue().Message() != nil {
				v.Map().Range(func(_ protoreflect.MapKey, mv protoreflect.Value) bool {
					deep = msgTooDeep(mv.Message(), depth+1, max)
					return !deep
				})
			}
		case fd.IsList():
			if fd.Message() != nil {
				l := v.List()
				for i := 0; i < l.Len() && !deep; i++ {
					deep = msgTooDeep(l.Get(i).Message(), depth+1, max)
				}
			}
		case fd.Message() != nil:
			deep = msgTooDeep(v.Message(), depth+1, max)
		}
		return !deep
	})
	return deep || rawTooDeep(m.GetUnknown(), depth, max)
}

// rawTooDeep: b to (część) zawartości wiadomości na głębokości depth.
func rawTooDeep(b []byte, depth, max int) bool {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return false
		}
		b = b[n:]
		var inner []byte
		switch typ {
		case protowire.BytesType:
			inner, n = protowire.ConsumeBytes(b)
		case protowire.StartGroupType:
			inner, n = protowire.ConsumeGroup(num, b)
		default:
			n = protowire.ConsumeFieldValue(num, typ, b)
		}
		if n < 0 {
			return false
		}
		b = b[n:]
		if inner != nil && isWire(inner) && (depth+1 > max || rawTooDeep(inner, depth+1, max)) {
			return true
		}
	}
	return false
}

// isWire: czy niepuste bajty w całości są poprawnym ciągiem pól formatu wire.
func isWire(b []byte) bool {
	if len(b) == 0 {
		return false
	}
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 || typ == protowire.EndGroupType {
			return false
		}
		b = b[n:]
		if n = protowire.ConsumeFieldValue(num, typ, b); n < 0 {
			return false
		}
		b = b[n:]
	}
	return true
}
