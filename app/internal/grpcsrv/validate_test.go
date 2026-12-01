package grpcsrv

import (
	"testing"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"

	"thesis/app/internal/grpcsrv/pb"
)

// nested buduje pole nieznane (nr 15) zagnieżdżone levels razy: każdy poziom to wiadomość z jednym polem bytes.
func nested(levels int) []byte {
	b := protowire.AppendVarint(protowire.AppendTag(nil, 1, protowire.VarintType), 1)
	for i := 0; i < levels; i++ {
		b = protowire.AppendBytes(protowire.AppendTag(nil, 15, protowire.BytesType), b)
	}
	return b
}

func order(unknownLevels int) *pb.CreateOrderRequest {
	r := &pb.CreateOrderRequest{UserId: 1, Items: []*pb.NewItem{{ProductId: 1, Quantity: 1}}}
	if unknownLevels > 0 {
		r.ProtoReflect().SetUnknown(nested(unknownLevels))
	}
	return r
}

func TestValidatorDepth(t *testing.T) {
	c5 := Validator(true, true, 100, 8)
	c4 := Validator(true, false, 100, 8)
	cases := []struct {
		name   string
		v      func(any) error
		req    any
		reject bool
	}{
		{"zwykłe zamówienie C5", c5, order(0), false},
		{"GetUser C5", c5, &pb.GetUserRequest{Id: 1}, false},
		// wiadomość (1) + 7 poziomów pola nieznanego = 8: na granicy, przyjęte (jak JSON o głębokości 8)
		{"głębokość 8 C5", c5, order(7), false},
		{"głębokość 9 C5", c5, order(8), true},
		{"głębokość 41 C5", c5, order(40), true},
		{"głębokość 41 bez złożoności (C4)", c4, order(40), false},
	}
	for _, c := range cases {
		err := c.v(c.req)
		if (err != nil) != c.reject {
			t.Errorf("%s: err=%v, oczekiwano odrzucenia=%v", c.name, err, c.reject)
		}
		if err != nil && status.Code(err) != codes.InvalidArgument {
			t.Errorf("%s: kod %v, oczekiwano InvalidArgument", c.name, status.Code(err))
		}
	}
}

// Wiadomość z polem nieznanym musi przejść przez serializację (tak jak przez sieć).
func TestValidatorDepthAfterWire(t *testing.T) {
	b, err := proto.Marshal(order(20))
	if err != nil {
		t.Fatal(err)
	}
	var r pb.CreateOrderRequest
	if err := proto.Unmarshal(b, &r); err != nil {
		t.Fatal(err)
	}
	if Validator(false, true, 100, 8)(&r) == nil {
		t.Fatal("głęboka wiadomość po serializacji nie została odrzucona")
	}
}
