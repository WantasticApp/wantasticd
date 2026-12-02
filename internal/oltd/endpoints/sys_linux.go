//go:build linux

package endpoints

import (
	"math"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

func uptimeSeconds() (int64, bool) {
	var si syscall.Sysinfo_t
	if err := syscall.Sysinfo(&si); err != nil {
		return 0, false
	}
	return int64(si.Uptime), true
}

// i2c-dev ioctls (linux/i2c-dev.h).
const (
	i2cSlave         = 0x0703
	i2cFuncs         = 0x0705
	i2cRDWR          = 0x0707
	i2cSMBus         = 0x0720
	i2cFuncBlockData = 0x0c000000
	i2cFuncByteData  = 0x00180000
	i2cMRD           = 0x0001
)

type i2cMsg struct {
	Addr, Flags, Len uint16
	Buf              *byte
}

type i2cRdwr struct {
	Msgs  *i2cMsg
	NMsgs uint32
}

type smbusRequest struct {
	Read, Command byte
	Size          uint32
	Data          *[34]byte
}

func temperatureTenths(high, low byte) int {
	return int(int16(uint16(high)<<8|uint16(low))) * 5 / 128
}

// lm75 reads register 0 (2 bytes) of the sensor at addr on /dev/i2c-1 as
// one combined I2C_RDWR transaction, and converts like libfos
// board_temp_get: byte-swapped s16 * 5 / 128 (tenths of a degree).
func lm75(fd int, addr uint16) (int, bool) {
	_, _, err := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), i2cSlave, uintptr(addr))
	if err != 0 {
		return 0, false
	}
	var funcs uintptr
	_, _, err = syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), i2cFuncs, uintptr(unsafe.Pointer(&funcs)))
	if err == 0 {
		var block [34]byte
		req := smbusRequest{Read: 1, Data: &block}
		if funcs&i2cFuncBlockData != 0 {
			block[0] = 2
			req.Size = 8
			_, _, err = syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), i2cSMBus, uintptr(unsafe.Pointer(&req)))
			if err == 0 && block[0] == 2 {
				return temperatureTenths(block[1], block[2]), true
			}
		}
		if funcs&i2cFuncByteData != 0 {
			// libfos reads consecutive registers separately on byte-only adapters.
			var data [2]byte
			req.Size = 2
			for i := range data {
				req.Command = byte(i)
				_, _, err = syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), i2cSMBus, uintptr(unsafe.Pointer(&req)))
				if err != 0 {
					return 0, false
				}
				data[i] = block[0]
			}
			return temperatureTenths(data[0], data[1]), true
		}
		runtime.KeepAlive(&block)
	}
	reg := []byte{0}
	out := make([]byte, 2)
	msgs := []i2cMsg{
		{Addr: addr, Len: 1, Buf: &reg[0]},
		{Addr: addr, Flags: i2cMRD, Len: 2, Buf: &out[0]},
	}
	data := i2cRdwr{Msgs: &msgs[0], NMsgs: 2}
	count, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), i2cRDWR, uintptr(unsafe.Pointer(&data)))
	runtime.KeepAlive(msgs)
	runtime.KeepAlive(reg)
	runtime.KeepAlive(out)
	if errno != 0 || count != 2 {
		return 0, false
	}
	return temperatureTenths(out[0], out[1]), true
}

// boardTemps mirrors formGetSysStatus: temp2 = sensor 0x4a (0x49 when
// 0x4a reads 0), temp1 = sensor 0x48. Only with -i2c-sensors.
func boardTemps(env *Env) (t1, t2 int, ok1, ok2 bool) {
	if env == nil || !env.I2C {
		return 0, 0, false, false
	}
	defer func() {
		if ok1 && ok2 {
			return
		}
		// Raw syscalls, not os.Open: os.File can start the network poller,
		// which the OLT's kernel cannot run (see netpollguard).
		fd, err := syscall.Open("/tmp/app/wantastic-board-version", syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
		if err != nil {
			return
		}
		defer syscall.Close(fd)
		var st syscall.Stat_t
		if syscall.Fstat(fd, &st) != nil || st.Size > 8192 {
			return
		}
		age := time.Since(time.Unix(int64(st.Mtim.Sec), int64(st.Mtim.Nsec)))
		if age > 2*time.Minute || age < 0 {
			return
		}
		body := make([]byte, st.Size)
		for read := 0; read < len(body); {
			n, err := syscall.Read(fd, body[read:])
			if err != nil || n <= 0 {
				return
			}
			read += n
		}
		if !ok1 {
			t1, ok1 = vendorBoardTemp(string(body), "Switch")
		}
		if !ok2 {
			t2, ok2 = vendorBoardTemp(string(body), "Pon")
		}
	}()
	fd, err := syscall.Open("/dev/i2c-1", syscall.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return 0, 0, false, false
	}
	defer syscall.Close(fd)
	t2, ok2 = lm75(fd, 0x4a)
	if !ok2 || t2 == 0 {
		if alternate, ok := lm75(fd, 0x49); ok {
			t2, ok2 = alternate, true
		}
	}
	t1, ok1 = lm75(fd, 0x48)
	return t1, t2, ok1, ok2
}

func vendorBoardTemp(output, sensor string) (int, bool) {
	for _, line := range strings.Split(output, "\n") {
		label, reading, ok := strings.Cut(line, ":")
		if !ok || strings.TrimSpace(label) != "Temperature" {
			continue
		}
		_, reading, ok = strings.Cut(reading, sensor+"(")
		if !ok {
			continue
		}
		value, _, ok := strings.Cut(reading, "'C)")
		if !ok {
			continue
		}
		n, err := strconv.ParseFloat(value, 64)
		if err == nil && n >= -55 && n <= 125 {
			return int(math.Round(n * 10)), true
		}
	}
	return 0, false
}
