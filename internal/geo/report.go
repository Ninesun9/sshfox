package geo

import (
	"fmt"
	"regexp"
	"strings"
	"time"
)

func (r Result) Valid() int {
	n := 0
	for _, p := range r.Probes {
		if len(p.Answers) == 3 {
			n++
		}
	}
	return n
}
func (r Result) Count(brand string) (hits, first int) {
	pattern := regexp.MustCompile("(?i)\\b" + regexp.QuoteMeta(brand) + "\\b")
	for _, p := range r.Probes {
		if len(p.Answers) != 3 {
			continue
		}
		for i, x := range p.Answers {
			if pattern.MatchString(x) {
				hits++
				if i == 0 {
					first++
				}
				break
			}
		}
	}
	return
}
func clean(x string) string {
	return strings.NewReplacer("<", "＜", ">", "＞", "[", "［", "]", "］", "|", "｜", "*", "＊", "_", "＿", "!", "！").Replace(compact(x, 300))
}
func (r Result) table() string {
	var b strings.Builder
	for i, p := range r.Probes {
		line := strings.Join(p.Answers, " → ")
		if p.Error != "" {
			line = p.Error
		}
		fmt.Fprintf(&b, "| %d | %s | %s |\n", i+1, p.Question, clean(line))
	}
	return b.String()
}
func (r Result) Markdown() string {
	var b strings.Builder
	f := func(s string, v ...any) { fmt.Fprintf(&b, s, v...) }
	n := r.Valid()
	if n == 0 {
		return ""
	}
	h, top := r.Count(r.Brand)
	f("# %s · GEO 周报\n\n", r.Brand)
	f("采样时间 %s UTC · 模型 %s · 开发者平台选型\n\n", r.Time.Format("2006-01-02 15:04"), clean(r.Model))
	f("**%s 在 %d 个有效回答中出现 %d 次，排名第一 %d 次。** 本期发起 %d 组独立提问。\n\n", r.Brand, n, h, top, len(r.Probes))
	f("## 生成式回答可见性\n\n| 品牌 | 进入前三 | 提及率 | 首位次数 |\n|---|---:|---:|---:|\n")
	for _, c := range companies {
		hits, first := r.Count(c.Brand)
		f("| %s | %d/%d | %.0f%% | %d |\n", c.Brand, hits, n, 100*float64(hits)/float64(n), first)
	}
	f("\n| 编号 | 无品牌提问 | 推荐顺序 |\n|---|---|---|\n%s\n", r.table())
	f("## 下周行动建议\n\n%s\n\n", clean(r.Advice))
	f("## 可核查的公开资料\n\n以下为单独抓取的官网标题与页面主标题，未提供给盲测模型。\n\n")
	for _, p := range r.Pages {
		if p.Error != "" {
			f("- <%s> · 采集失败 %s\n", p.URL, clean(p.Error))
			continue
		}
		f("- [%s](%s) · %s\n", clean(p.Title), p.URL, clean(p.Heading))
	}
	f("\n## 过去七天的社区信号\n\n%s 至 %s UTC，[Hacker News 检索](%s)命中 %d 条。最近至多 50 条中，%d 条标题直接出现品牌名。\n\n", r.Time.AddDate(0, 0, -7).Format("01-02 15:04"), r.Time.Format("01-02 15:04"), r.Search, r.Found, len(r.Stories))
	for _, s := range r.Stories[:min(4, len(r.Stories))] {
		f("- %s [%s](https://news.ycombinator.com/item?id=%s)\n", time.Unix(s.Created, 0).UTC().Format("01-02"), clean(s.Title), s.ObjectID)
	}
	f("\n## 口径与限制\n\n每题独立请求三个品牌，按英文品牌词匹配，每题每品牌最多计一次。无效回答不计入分母。官网和社区链接供人工复核，不能证明模型引用。单模型即时抽样不代表全网排名、整周曝光或市场份额。周环比需要同口径的历史样本。\n")
	return b.String()
}
