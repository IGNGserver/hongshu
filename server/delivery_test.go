package main

import "testing"

func TestLateArrivalOrderAndReceipt(t *testing.T) {
	a, _ := newApp(testDB(t), "http://localhost:8080", "1", "", "")
	c := apiTest{t: t, a: a}
	phone := c.call("POST", "/api/login", "", map[string]string{"password": "1", "kind": "android"}, 200)
	auth := phone["token"].(string)
	if !hasFeature(c.call("GET", "/api/me", auth, nil, 200), "arrival_order") {
		t.Fatal("missing feature")
	}
	c.call("PATCH", "/api/devices/"+phone["device"].(map[string]any)["id"].(string), auth, map[string]bool{"upload": true}, 200)
	c.call("PUT", "/api/sims", auth, simRegistration{"5550110", "A", 1}, 200)
	newer := Incoming{Sender: "5550120", Receiver: "5550110", Body: "ordinary meeting notice", Timestamp: 1700000000000, SubscriptionID: 1}
	late := newer
	late.Timestamp -= 86400000
	late.Body = "ordinary late letter"
	response := c.call("POST", "/api/messages", auth, map[string]any{"messages": []Incoming{newer, late}}, 200)
	if response["received_at"].(float64) <= 0 || response["committed_at"].(float64) < response["received_at"].(float64) {
		t.Fatal("missing receipt timing")
	}
	for query, id := range map[string]int{"": 1, "&order=arrival": 2, "&order=arrival&before=2": 1, "&order=arrival&q=meeting": 1, "&order=arrival&sim=5550110": 2, "&order=arrival&group=other": 2} {
		rows := c.call("GET", "/api/messages?limit=1"+query, auth, nil, 200)["messages"].([]any)
		if len(rows) != 1 || int(rows[0].(map[string]any)["id"].(float64)) != id {
			t.Fatal("wrong message order", query)
		}
	}
}
