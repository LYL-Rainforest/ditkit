package smart

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

// UnsupportedDisk 是系统已经识别、但硬件本身不提供 SMART 的设备。
// smartctl --scan 只返回它认为可读的盘，这类设备不会出现在那里；
// 单独列出来是为了避免用户误以为软件漏扫了刚插上的盘。
type UnsupportedDisk struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Label  string `json:"label"`
	Reason string `json:"reason"`
}

// runCommand 与 run 的区别：run 固定调用 smartctl，runCommand 可调用任意系统命令。
// Runner 替身同时覆盖两条路径，方便测试注入。
func (c Client) runCommand(ctx context.Context, name string, args ...string) ([]byte, error) {
	if c.Runner != nil {
		return c.Runner(ctx, name, args...)
	}
	return exec.CommandContext(ctx, name, args...).Output()
}

// 只枚举外置物理盘；APFS 合成盘、磁盘映像、内置盘都不在这里。
var externalPhysicalDiskRE = regexp.MustCompile(`(?m)^/dev/(disk\d+)\s+\(external,\s+physical\):`)

// ScanUnsupported 找出外置物理盘里系统明确报告 SMART Status = Not Supported 的设备。
// 只调用系统自带的 diskutil 读取属性、不打开设备、不需要 root。
// 枚举失败时返回错误，由调用方降级（API 层吞掉错误且不缓存失败结果），
// 避免一次临时故障让「不支持 SMART」的提示在整个 TTL 内都消失。
func (c Client) ScanUnsupported(ctx context.Context) ([]UnsupportedDisk, error) {
	out, err := c.runCommand(ctx, "diskutil", "list")
	if err != nil && len(out) == 0 {
		return nil, fmt.Errorf("枚举物理磁盘失败: %w", err)
	}
	matches := externalPhysicalDiskRE.FindAllStringSubmatch(string(out), -1)
	result := make([]UnsupportedDisk, 0, len(matches))
	for _, m := range matches {
		device := "/dev/" + m[1]
		info, err := c.runCommand(ctx, "diskutil", "info", "-plist", device)
		if err != nil || len(info) == 0 {
			continue
		}
		d, err := parsePlistDict(info)
		if err != nil {
			continue
		}
		if !strings.EqualFold(strings.TrimSpace(d.stringValue("SMARTStatus")), "Not Supported") {
			continue
		}
		if d.boolValue("Internal") {
			continue
		}
		label := strings.TrimSpace(d.stringValue("MediaName"))
		if label == "" {
			label = device
		}
		if protocol := strings.TrimSpace(d.stringValue("BusProtocol")); protocol != "" {
			label += " · " + protocol
		}
		if size := d.intValue("TotalSize"); size > 0 {
			label += " · " + FormatBytes(float64(size))
		}
		// 硬件名（如「Me SK hynix」）用户认不出来，补上卷名，例如 LYL-M2S05。
		if volume := volumeNameOf(ctx, c, string(out), m[1]); volume != "" {
			label = volume + "（" + label + "）"
		}
		sum := sha256.Sum256([]byte(device))
		result = append(result, UnsupportedDisk{
			ID:     "unsupported_" + hex.EncodeToString(sum[:])[:10],
			Name:   device,
			Label:  label,
			Reason: "系统报告该设备不支持 SMART（Not Supported），smartctl 无法读取健康数据",
		})
	}
	return result, nil
}

// volumeNameOf 从 diskutil list 里找到该盘的第一个分区，再读它的卷名。
// 读不到就返回空串——卷名只是让提示更好认，不能影响设备是否列出。
func volumeNameOf(ctx context.Context, c Client, list, disk string) string {
	re := regexp.MustCompile(`(?m)^\s*\d+:\s+.*\s` + regexp.QuoteMeta(disk) + `s\d+\s*$`)
	m := re.FindStringSubmatch(list)
	if len(m) == 0 {
		return ""
	}
	part := m[0]
	fields := strings.Fields(part)
	identifier := fields[len(fields)-1]
	info, err := c.runCommand(ctx, "diskutil", "info", "-plist", "/dev/"+identifier)
	if err != nil || len(info) == 0 {
		return ""
	}
	d, err := parsePlistDict(info)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(d.stringValue("VolumeName"))
}

// plist 是 key/value 交替的字典；这里只需要读几个标量字段，
// 用 encoding/xml 顺序捕获子元素比引入第三方 plist 库更轻。
type plistElement struct {
	XMLName xml.Name
	Text    string `xml:",chardata"`
}

type plistDict struct {
	Elements []plistElement `xml:",any"`
}

func parsePlistDict(data []byte) (plistDict, error) {
	var doc struct {
		Dict plistDict `xml:"dict"`
	}
	if err := xml.Unmarshal(data, &doc); err != nil {
		return plistDict{}, err
	}
	return doc.Dict, nil
}

func (d plistDict) value(key string) (plistElement, bool) {
	for i := 0; i+1 < len(d.Elements); i++ {
		if d.Elements[i].XMLName.Local == "key" && strings.TrimSpace(d.Elements[i].Text) == key {
			return d.Elements[i+1], true
		}
	}
	return plistElement{}, false
}

func (d plistDict) stringValue(key string) string {
	v, ok := d.value(key)
	if !ok || (v.XMLName.Local != "string" && v.XMLName.Local != "integer") {
		return ""
	}
	return strings.TrimSpace(v.Text)
}

func (d plistDict) boolValue(key string) bool {
	v, ok := d.value(key)
	return ok && v.XMLName.Local == "true"
}

func (d plistDict) intValue(key string) int64 {
	n, _ := strconv.ParseInt(d.stringValue(key), 10, 64)
	return n
}
