package smart

import (
	"context"
	"fmt"
	"strings"
	"testing"
)

const fakeDiskUtilList = `/dev/disk0 (internal, physical):
   #:                       TYPE NAME                    SIZE       IDENTIFIER
   0:      GUID_partition_scheme                        *2.0 TB     disk0

/dev/disk3 (synthesized):
   0:      APFS Container Scheme -                      +2.0 TB     disk3

/dev/disk6 (external, physical):
   0:      GUID_partition_scheme                        *512.1 GB   disk6
   1:       Microsoft Basic Data LYL-M2S05               512.1 GB   disk6s1

/dev/disk4 (disk image):
   0:      GUID_partition_scheme                        +24.7 MB    disk4
`

func plistFixture(status, internal, media, protocol string) string {
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>BusProtocol</key><string>%s</string>
<key>Internal</key><%s/>
<key>MediaName</key><string>%s</string>
<key>SMARTStatus</key><string>%s</string>
<key>TotalSize</key><integer>512110190592</integer>
</dict></plist>`, protocol, internal, media, status)
}

func volumePlistFixture(name string) string {
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>VolumeName</key><string>%s</string></dict></plist>`, name)
}

func unsupportedRunner(list string, infos map[string]string, fail bool) func(context.Context, string, ...string) ([]byte, error) {
	return func(_ context.Context, name string, args ...string) ([]byte, error) {
		if name != "diskutil" {
			return nil, fmt.Errorf("unexpected command %s", name)
		}
		if fail {
			return nil, fmt.Errorf("diskutil failed")
		}
		if len(args) == 1 && args[0] == "list" {
			return []byte(list), nil
		}
		if len(args) == 3 && args[0] == "info" && args[1] == "-plist" {
			out, ok := infos[args[2]]
			if !ok {
				return nil, fmt.Errorf("no info for %s", args[2])
			}
			return []byte(out), nil
		}
		return nil, fmt.Errorf("unexpected args %v", args)
	}
}

func TestScanUnsupportedFindsExternalDiskWithoutSMART(t *testing.T) {
	c := Client{Runner: unsupportedRunner(fakeDiskUtilList, map[string]string{
		"/dev/disk6":   plistFixture("Not Supported", "false", "Me SK hynix", "USB"),
		"/dev/disk6s1": volumePlistFixture("LYL-M2S05"),
	}, false)}
	disks, err := c.ScanUnsupported(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(disks) != 1 {
		t.Fatalf("应只列出外置不支持盘，got %d: %+v", len(disks), disks)
	}
	d := disks[0]
	if d.Name != "/dev/disk6" {
		t.Errorf("设备名错误: %s", d.Name)
	}
	if !strings.Contains(d.Label, "LYL-M2S05") {
		t.Errorf("标签缺少卷名: %s", d.Label)
	}
	if !strings.Contains(d.Label, "Me SK hynix") || !strings.Contains(d.Label, "USB") {
		t.Errorf("标签缺少型号或接口: %s", d.Label)
	}
	if !strings.Contains(d.Label, "GiB") {
		t.Errorf("标签缺少容量: %s", d.Label)
	}
	if !strings.Contains(d.Reason, "不支持 SMART") {
		t.Errorf("原因说明不清: %s", d.Reason)
	}
	if !strings.HasPrefix(d.ID, "unsupported_") || len(d.ID) != len("unsupported_")+10 {
		t.Errorf("ID 格式错误: %s", d.ID)
	}
}

func TestScanUnsupportedSkipsInternalAndSupported(t *testing.T) {
	cases := []struct {
		name string
		info string
	}{
		{"支持 SMART", plistFixture("Supported", "false", "Me SK hynix", "USB")},
		{"内置盘", plistFixture("Not Supported", "true", "内置盘", "NVMe")},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := Client{Runner: unsupportedRunner(fakeDiskUtilList, map[string]string{
				"/dev/disk6": tc.info,
			}, false)}
			disks, err := c.ScanUnsupported(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			if len(disks) != 0 {
				t.Fatalf("不应列出该设备: %+v", disks)
			}
		})
	}
}

// 枚举失败要向上报错，让 API 层跳过缓存、下次刷新还能重试；
// API 层会吞掉这个错误，不影响正常的 SMART 列表。
func TestScanUnsupportedReturnsErrorOnDiskutilFailure(t *testing.T) {
	c := Client{Runner: unsupportedRunner(fakeDiskUtilList, nil, true)}
	disks, err := c.ScanUnsupported(context.Background())
	if err == nil {
		t.Fatal("枚举失败应返回错误供上层决定是否缓存")
	}
	if len(disks) != 0 {
		t.Fatalf("失败时应返回空列表: %+v", disks)
	}
}
