package main

import (
	"encoding/binary"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/danielpaulus/go-ios/ios"
	"howett.net/plist"
)

// fakeUsbmuxd listens on the TCP address of USBMUXD_SOCKET_ADDRESS (as netmuxd forwarded by the connector) and reads
// one request, reply answers it (nil: no answer)
func fakeUsbmuxd(t *testing.T, reply []byte) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	t.Setenv("USBMUXD_SOCKET_ADDRESS", listener.Addr().String())
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		var header ios.UsbMuxHeader
		if binary.Read(conn, binary.LittleEndian, &header) != nil {
			return
		}
		if _, err := io.CopyN(io.Discard, conn, int64(header.Length)-16); err != nil {
			return
		}
		if reply == nil {
			// silent: the connection stays open until the end of the test
			time.Sleep(5 * time.Second)
			return
		}
		header.Length = 16 + uint32(len(reply))
		if binary.Write(conn, binary.LittleEndian, header) == nil {
			conn.Write(reply)
		}
	}()
}

func TestAddNetworkDeviceReadsTheReply(t *testing.T) {
	fakeUsbmuxd(t, ios.ToPlistBytes(map[string]interface{}{"MessageType": "Result", "Number": 0}))
	if err := addNetworkDevice("00008030-TEST", "192.0.2.1"); err != nil {
		t.Fatalf("addNetworkDevice: %v", err)
	}
}

func TestAddNetworkDeviceAddedByNetmuxd(t *testing.T) {
	fakeUsbmuxd(t, ios.ToPlistBytes(map[string]interface{}{"Result": 1}))
	if err := addNetworkDevice("00008030-TEST", "192.0.2.1"); err != nil {
		t.Fatalf("addNetworkDevice: %v", err)
	}
}

func TestAddNetworkDeviceNotAddedIsAnError(t *testing.T) {
	for _, reply := range []map[string]interface{}{
		{"Result": 0},
		{"MessageType": "Result", "Number": 1},
		{"MessageType": "Attached"},
	} {
		fakeUsbmuxd(t, ios.ToPlistBytes(reply))
		err := addNetworkDevice("00008030-TEST", "192.0.2.1")
		if err == nil {
			t.Fatalf("addNetworkDevice of the reply %v: want an error", reply)
		}
		if _, ok := reply["Result"]; ok && !strings.Contains(err.Error(), "netmuxd did not add the device (Result: 0)") {
			t.Fatalf("addNetworkDevice of the reply %v: the error does not tell it: %v", reply, err)
		}
	}
}

func TestAddNetworkDeviceTimesOutOnASilentNetmuxd(t *testing.T) {
	defer func(timeout time.Duration) { muxTimeout = timeout }(muxTimeout)
	muxTimeout = 200 * time.Millisecond
	fakeUsbmuxd(t, nil)
	done := make(chan error, 1)
	go func() { done <- addNetworkDevice("00008030-TEST", "192.0.2.1") }()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "timeout") {
			t.Fatalf("addNetworkDevice: want a timeout error, got %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("addNetworkDevice still waits for the reply of a silent netmuxd")
	}
}

func TestDevModeRefusesAnUnknownAction(t *testing.T) {
	// no usbmuxd: the action is checked before the device is asked
	t.Setenv("USBMUXD_SOCKET_ADDRESS", "127.0.0.1:1")
	err := devMode("00008030-TEST", "disable")
	if err == nil || !strings.Contains(err.Error(), "the action must be arm or enable, but it is 'disable'") {
		t.Fatalf("devMode: %v", err)
	}
}

// fakeLockdown serves the requests of a lockdown session on the TCP address of USBMUXD_SOCKET_ADDRESS: the device
// list of usbmuxd with the device, its pair record, the connection to lockdown, then lockdown answers StartSession
// with the error, as a device that refuses the pair record of the host
func fakeLockdown(t *testing.T, udid string, sessionError string) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	t.Setenv("USBMUXD_SOCKET_ADDRESS", listener.Addr().String())
	pairRecord := ios.ToPlistBytes(map[string]interface{}{"HostID": "HOST-ID", "SystemBUID": "SYSTEM-BUID"})
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go serveLockdown(conn, udid, pairRecord, sessionError)
		}
	}()
}

// serveLockdown answers the usbmuxd requests of one connection until it connects to lockdown, then StartSession
func serveLockdown(conn net.Conn, udid string, pairRecord []byte, sessionError string) {
	defer conn.Close()
	for {
		var header ios.UsbMuxHeader
		if binary.Read(conn, binary.LittleEndian, &header) != nil {
			return
		}
		payload := make([]byte, int(header.Length)-16)
		if _, err := io.ReadFull(conn, payload); err != nil {
			return
		}
		var request map[string]interface{}
		if _, err := plist.Unmarshal(payload, &request); err != nil {
			return
		}
		var reply map[string]interface{}
		switch request["MessageType"] {
		case "ListDevices":
			reply = map[string]interface{}{"DeviceList": []interface{}{map[string]interface{}{
				"DeviceID": 1, "MessageType": "Attached",
				"Properties": map[string]interface{}{"DeviceID": 1, "SerialNumber": udid, "ConnectionType": "USB"},
			}}}
		case "ReadPairRecord":
			reply = map[string]interface{}{"PairRecordData": pairRecord}
		default:
			reply = map[string]interface{}{"MessageType": "Result", "Number": 0}
		}
		body := ios.ToPlistBytes(reply)
		header.Length = 16 + uint32(len(body))
		if binary.Write(conn, binary.LittleEndian, header) != nil {
			return
		}
		conn.Write(body)
		if request["MessageType"] == "Connect" {
			break
		}
	}
	// lockdown: a plist with its length (big endian) each way
	var length uint32
	if binary.Read(conn, binary.BigEndian, &length) != nil {
		return
	}
	if _, err := io.CopyN(io.Discard, conn, int64(length)); err != nil {
		return
	}
	body := ios.ToPlistBytes(map[string]interface{}{"Request": "StartSession", "Error": sessionError})
	if binary.Write(conn, binary.BigEndian, uint32(len(body))) == nil {
		conn.Write(body)
	}
}

func TestLockdownTellsTheRefusalOfThePairRecord(t *testing.T) {
	fakeLockdown(t, "00008030-TEST", "InvalidHostID")
	err := lockdownSession("00008030-TEST")
	if err == nil || !strings.Contains(err.Error(), "failed to start new lockdown session: InvalidHostID") {
		t.Fatalf("lockdownSession: want the error of StartSession, got %v", err)
	}
}

func TestLockdownTimesOutOnASilentUsbmuxd(t *testing.T) {
	defer func(timeout time.Duration) { lockdownTimeout = timeout }(lockdownTimeout)
	lockdownTimeout = 200 * time.Millisecond
	fakeUsbmuxd(t, nil)
	done := make(chan error, 1)
	go func() { done <- lockdownSession("00008030-TEST") }()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "did not answer within") {
			t.Fatalf("lockdownSession: want a timeout error, got %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("lockdownSession still waits for a silent usbmuxd")
	}
}
