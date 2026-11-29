package roomcast

import (
	"errors"
	"sync"
)

// Exported functions are the gomobile surface the Swift app calls.
// One broadcast at a time. Stop is safe to call twice.

var (
	globalMu sync.Mutex
	global   *server

	errAlreadyRunning = errors.New("the broadcast is already running")
)

// Start opens the listener page on httpPort and WebRTC media on icePort.
// ip and iface come from SelectHost. title is the session name on the
// listener page, host is the "from …" device name, and startedUnix is the
// broadcast clock (unix seconds) so a rebind does not reset the timer.
// startedUnix <= 0 means "now". listenerLimit is how many listeners may
// join at once. 0 means unlimited (Pro). The free plan passes freeListenerCap.
func Start(httpPort int, icePort int, ip string, iface string, title string, host string, startedUnix int64, listenerLimit int) error {
	next, err := newServer(httpPort, icePort, ip, iface, title, host, startedUnix, listenerLimit)
	if err != nil {
		return err
	}
	globalMu.Lock()
	defer globalMu.Unlock()
	if global != nil {
		next.stop()
		return errAlreadyRunning
	}
	global = next
	return nil
}

// Stop closes the page, the listeners, and the sockets.
func Stop() {
	globalMu.Lock()
	current := global
	global = nil
	globalMu.Unlock()
	if current != nil {
		current.stop()
	}
}

// PublishOpus sends one 20 ms Opus packet to every connected listener.
func PublishOpus(packet []byte) {
	globalMu.Lock()
	current := global
	globalMu.Unlock()
	if current != nil {
		current.publish(packet)
	}
}

// SetListenerLimit changes the cap on the running broadcast.
// 0 means unlimited. A listener who is already in the room stays;
// the next one past the cap is refused.
func SetListenerLimit(listenerLimit int) {
	globalMu.Lock()
	current := global
	globalMu.Unlock()
	if current != nil {
		current.setListenerLimit(listenerLimit)
	}
}

// AtListenerCap reports whether another listener would be refused.
// An unlimited broadcast is never at the cap.
func AtListenerCap() bool {
	globalMu.Lock()
	current := global
	globalMu.Unlock()
	if current == nil {
		return false
	}
	return current.atListenerCap()
}

// ListenerCount is how many phones have a connected WebRTC session.
func ListenerCount() int {
	globalMu.Lock()
	current := global
	globalMu.Unlock()
	if current == nil {
		return 0
	}
	return current.listenerCount()
}
