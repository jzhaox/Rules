package main

import "testing"

func TestSelection(t *testing.T) {
	nodes := []Node{
		{ID: "1", Name: "广东佛山", Line: 1, Public: true, Status: "online"},
		{ID: "2", Name: "广东广州", Line: 2, Public: true, Status: "online"},
		{ID: "3", Name: "广东广州", Line: 1, Public: true, Status: "offline"}}
	if n, _ := match(nodes, "广州", 1, true); n.ID != "" {
		t.Fatal("strict must skip")
	}
	if n, alt := match(nodes, "广州", 1, false); n.ID != "1" || !alt {
		t.Fatal("backup")
	}
	nodes[2].Status = "online"
	if n, alt := match(nodes, "广州", 1, false); n.ID != "3" || alt {
		t.Fatal("prefer original")
	}
}
func TestSummary(t *testing.T) {
	cases := []struct {
		h    []Hop
		want string
	}{
		{[]Hop{{ASN: "AS4837"}, {ASN: "AS9929"}, {ASN: "10099"}}, "联通 9929 + 联通国际 10099"},
		{[]Hop{{ASN: "AS58453"}, {ASN: "AS58807"}}, "移动 CMIN2"},
		{[]Hop{{ASN: "AS58453", IP: "223.120.161.6"}}, "移动 CMI / CMIN2 待核"},
		{[]Hop{{IP: "202.97.1.1"}, {IP: "59.43.1.2"}, {IP: "59.43.1.3"}}, "163 + CN2 混合（GT 待核）"},
		{[]Hop{{IP: "59.43.0.1"}, {IP: "59.43.0.2"}, {IP: "59.43.0.3"}}, "CN2（疑似 GIA）"},
	}
	for _, c := range cases {
		if got := classify(c.h); got != c.want {
			t.Fatalf("got %s", got)
		}
	}
}
func TestTarget(t *testing.T) {
	for _, s := range []string{"127.0.0.1", "0.0.0.0", "10.0.0.2", "192.168.5.8", "172.31.0.9", "224.0.0.1", "fe80::1", "198.51.100.4", "100.64.0.1", "169.254.169.254", "test"} {
		if public(s) {
			t.Fatal(s)
		}
	}
	if !public("1.1.1.1") {
		t.Fatal("public IP")
	}
	if _, ok := outcome([]Hop{{IP: "1.1.1.1", Stats: &Stats{Sent: 2}}}, "1.1.1.1"); ok {
		t.Fatal("no replies")
	}
}
