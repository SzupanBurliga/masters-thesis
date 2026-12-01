package equiv

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"thesis/app/internal/grpcsrv/pb"
)

// O4 (zapis): to samo zamówienie złożone przez REST, GraphQL i gRPC daje równoważne odpowiedzi
// (użytkownik, status, pozycje), a błędne wejście (nieistniejący produkt) jest odrzucane we wszystkich trzech.
// Utworzone zamówienia są na końcu usuwane, żeby test nie zmieniał danych używanych w pomiarach.

type o4Result struct {
	UserID int64
	Status string
	Items  []item // Name i Price puste: odpowiedź O4 zawiera tylko id produktu
}

const o4Mutation = `mutation($in: NewOrder!){ createOrder(input:$in){ id status createdAt user{ id } items{ id quantity product{ id } } } }`

func cleanupOrders(t *testing.T, ids *[]int64) {
	url := os.Getenv("DB_URL")
	if url == "" {
		url = "postgres://postgres:test@localhost:5432/shop"
	}
	t.Cleanup(func() {
		if len(*ids) == 0 {
			return
		}
		ctx := context.Background()
		pool, err := pgxpool.New(ctx, url)
		if err != nil {
			t.Errorf("sprzątanie: %v", err)
			return
		}
		defer pool.Close()
		if _, err := pool.Exec(ctx, `DELETE FROM order_items WHERE order_id = ANY($1)`, *ids); err != nil {
			t.Errorf("sprzątanie order_items: %v", err)
		}
		if _, err := pool.Exec(ctx, `DELETE FROM orders WHERE id = ANY($1)`, *ids); err != nil {
			t.Errorf("sprzątanie orders: %v", err)
		}
	})
}

func checkTime(t *testing.T, iface, s string) {
	t.Helper()
	if _, err := time.Parse(time.RFC3339Nano, s); err != nil {
		t.Fatalf("%s: createdAt %q: %v", iface, s, err)
	}
}

func TestEquivO4(t *testing.T) {
	e := setup(t)
	var created []int64
	cleanupOrders(t, &created)

	for n := 0; n < 10; n++ {
		uid := int64(1 + (n*997)%e.userIDs)
		// jak newOrderBody w loadtests/lib/common.js (3 pozycje)
		in := map[string]any{"userId": uid, "items": []map[string]any{}}
		var pbItems []*pb.NewItem
		for i := 0; i < 3; i++ {
			pid, q := int64(1+(int(uid)+i*31)%5000), int32(1+i%5)
			in["items"] = append(in["items"].([]map[string]any), map[string]any{"productId": pid, "quantity": q})
			pbItems = append(pbItems, &pb.NewItem{ProductId: pid, Quantity: q})
		}

		// REST
		body, _ := json.Marshal(in)
		res, err := http.Post(e.rest.URL+"/orders", "application/json", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		var ro struct {
			ID        int64
			UserID    int64
			Status    string
			CreatedAt string
			Items     []struct {
				Quantity int32
				Product  struct{ ID int64 }
			}
		}
		err = json.NewDecoder(res.Body).Decode(&ro)
		res.Body.Close()
		if res.StatusCode != http.StatusCreated || err != nil {
			t.Fatalf("rest: kod %d, %v", res.StatusCode, err)
		}
		created = append(created, ro.ID)
		checkTime(t, "rest", ro.CreatedAt)
		a := o4Result{UserID: ro.UserID, Status: ro.Status}
		for _, it := range ro.Items {
			a.Items = append(a.Items, item{Quantity: it.Quantity, Product: it.Product.ID})
		}

		// GraphQL
		var gr struct {
			CreateOrder struct {
				ID        json.Number // gqlgen: ID jako int64, serializowany jako liczba
				Status    string
				CreatedAt string
				User      struct{ ID json.Number }
				Items     []struct {
					Quantity int32
					Product  struct{ ID json.Number }
				}
			}
		}
		if errs := gqlQuery(t, e.gql.URL, o4Mutation, map[string]any{"in": in}, &gr); len(errs) > 0 {
			t.Fatalf("graphql %v", errs)
		}
		gid, _ := gr.CreateOrder.ID.Int64()
		created = append(created, gid)
		checkTime(t, "graphql", gr.CreateOrder.CreatedAt)
		guid, _ := gr.CreateOrder.User.ID.Int64()
		b := o4Result{UserID: guid, Status: gr.CreateOrder.Status}
		for _, it := range gr.CreateOrder.Items {
			pid, _ := it.Product.ID.Int64()
			b.Items = append(b.Items, item{Quantity: it.Quantity, Product: pid})
		}

		// gRPC
		po, err := e.grpc.CreateOrder(context.Background(), &pb.CreateOrderRequest{UserId: uid, Items: pbItems})
		if err != nil {
			t.Fatal(err)
		}
		created = append(created, po.Id)
		checkTime(t, "grpc", po.CreatedAt)
		c := o4Result{UserID: po.UserId, Status: po.Status}
		for _, it := range po.Items {
			c.Items = append(c.Items, item{Quantity: it.Quantity, Product: it.Product.Id})
		}

		ja, _ := json.Marshal(a)
		jb, _ := json.Marshal(b)
		jc, _ := json.Marshal(c)
		if !bytes.Equal(ja, jb) || !bytes.Equal(jb, jc) || a.UserID != uid || len(a.Items) != 3 || a.Status != "NEW" {
			t.Fatalf("O4 user=%d niezgodne:\nrest=%s\ngql =%s\ngrpc=%s", uid, ja, jb, jc)
		}
		if ro.ID == gid || gid == po.Id || ro.ID == po.Id {
			t.Fatalf("O4: powtórzone id zamówień %d %d %d", ro.ID, gid, po.Id)
		}
	}
}

func TestEquivO4Invalid(t *testing.T) {
	e := setup(t)
	var created []int64
	cleanupOrders(t, &created)
	in := map[string]any{"userId": 1, "items": []map[string]any{{"productId": 99999999, "quantity": 1}}}

	body, _ := json.Marshal(in)
	res, err := http.Post(e.rest.URL+"/orders", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusBadRequest {
		t.Errorf("rest: kod %d, oczekiwano 400", res.StatusCode)
	}
	var gr struct{ CreateOrder *struct{ ID json.Number } }
	if errs := gqlQuery(t, e.gql.URL, o4Mutation, map[string]any{"in": in}, &gr); len(errs) == 0 {
		t.Errorf("graphql: oczekiwano błędu, utworzono %v", gr.CreateOrder)
		if gr.CreateOrder != nil {
			id, _ := gr.CreateOrder.ID.Int64()
			created = append(created, id)
		}
	}
	po, err := e.grpc.CreateOrder(context.Background(), &pb.CreateOrderRequest{UserId: 1, Items: []*pb.NewItem{{ProductId: 99999999, Quantity: 1}}})
	if status.Code(err) != codes.InvalidArgument {
		t.Errorf("grpc: %v, oczekiwano InvalidArgument", err)
		if po != nil {
			created = append(created, po.Id)
		}
	}
}
