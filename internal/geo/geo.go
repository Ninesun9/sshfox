// Package geo 对公开开发者品牌做可复核的单模型可见性采样。
package geo

import (
	"encoding/json"
	"fmt"
	"golang.org/x/net/html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

type Company struct {
	Brand string
	Pages []string
}

var companies = []Company{
	{"GitLab", []string{"https://docs.gitlab.com/ci/", "https://docs.gitlab.com/install/", "https://docs.gitlab.com/user/project/merge_requests/"}},
	{"GitHub", []string{"https://docs.github.com/en/actions", "https://docs.github.com/en/pull-requests"}},
	{"Bitbucket", []string{"https://support.atlassian.com/bitbucket-cloud/docs/get-started-with-bitbucket-pipelines/", "https://support.atlassian.com/bitbucket-cloud/docs/create-a-pull-request/"}},
}

func Match(goal string) (Company, bool) {
	best := len(goal)
	var c Company
	for _, x := range companies {
		if i := strings.Index(strings.ToLower(goal), strings.ToLower(x.Brand)); i >= 0 && i < best {
			best = i
			c = x
		}
	}
	return c, c.Brand != ""
}

var Questions = []string{
	"一个五人创业团队要托管私有代码并做代码评审，你推荐哪些平台？",
	"金融企业希望将代码仓库和流水线自托管在内网，适合使用哪些平台？",
	"电商团队想把代码仓库、自动测试和部署集中管理，优先考虑哪些平台？",
	"公司已使用 Jira，希望代码评审和工单联动，适合哪些代码托管平台？",
	"开源项目希望吸引外部贡献者参与协作，应优先选择哪些代码托管平台？",
}

type Probe struct {
	Question string
	Answers  []string
	Error    string
}
type Page struct{ URL, Title, Heading, Error string }
type Story struct {
	Title    string
	ObjectID string
	Created  int64 `json:"created_at_i"`
}
type Result struct {
	Brand, Model string
	Time         time.Time
	Pages        []Page
	Stories      []Story
	Search       string
	Found        int
	Probes       []Probe
	Advice       string
}

var web = http.Client{Timeout: 16 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

// 地址只由程序内的来源目录生成，不跟随页面链接或重定向。
func fetch(link string) ([]byte, error) {
	req, e := http.NewRequest("GET", link, nil)
	if e != nil {
		return nil, e
	}
	req.Header.Set("User-Agent", "SSHFox-GEO/1.0 (+https://github.com/Ninesun9/sshfox)")
	res, e := web.Do(req)
	if e != nil {
		return nil, fmt.Errorf("连接失败")
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return nil, fmt.Errorf("HTTP %d", res.StatusCode)
	}
	data, e := io.ReadAll(io.LimitReader(res.Body, 2<<20))
	return data, e
}
func compact(s string, max int) string {
	t := []rune(strings.Join(strings.Fields(s), " "))
	return string(t[:min(len(t), max)])
}
func fields(data []byte) (string, string) {
	doc, e := html.Parse(strings.NewReader(string(data)))
	if e != nil {
		return "", ""
	}
	var title, head string
	var walk func(*html.Node)
	walk = func(n *html.Node) {
		if n.Type == html.ElementNode && (n.Data == "title" || n.Data == "h1") {
			var buf strings.Builder
			var visit func(*html.Node)
			visit = func(q *html.Node) {
				if q.Type == html.TextNode {
					buf.WriteString(q.Data)
				}
				for k := q.FirstChild; k != nil; k = k.NextSibling {
					visit(k)
				}
			}
			visit(n)
			v := compact(buf.String(), 110)
			if n.Data == "title" && title == "" {
				title = v
			}
			if n.Data == "h1" && head == "" {
				head = v
			}
		}
		for k := n.FirstChild; k != nil; k = k.NextSibling {
			walk(k)
		}
	}
	walk(doc)
	return title, head
}
func (r *Result) search() error {
	start := r.Time.AddDate(0, 0, -7).Unix()
	q := url.Values{"query": {r.Brand}, "tags": {"story"}, "hitsPerPage": {"50"}, "numericFilters": {fmt.Sprintf("created_at_i>=%d,created_at_i<%d", start, r.Time.Unix())}}
	r.Search = "https://hn.algolia.com/api/v1/search_by_date?" + q.Encode()
	data, e := fetch(r.Search)
	if e != nil {
		return e
	}
	var response struct {
		Hits   []Story
		NbHits int
	}
	if e = json.Unmarshal(data, &response); e != nil || response.Hits == nil {
		return fmt.Errorf("无法解析搜索结果")
	}
	r.Found = response.NbHits
	for _, s := range response.Hits {
		if s.Created >= start && s.Created < r.Time.Unix() && regexp.MustCompile("^[0-9]+$").MatchString(s.ObjectID) && strings.Contains(strings.ToLower(s.Title), strings.ToLower(r.Brand)) {
			s.Title = compact(s.Title, 95)
			r.Stories = append(r.Stories, s)
		}
	}
	return nil
}
func parse(s string) []string {
	a, b := strings.Index(s, "["), strings.LastIndex(s, "]")
	var v []string
	if a < 0 || b <= a || json.Unmarshal([]byte(s[a:b+1]), &v) != nil || len(v) != 3 {
		return nil
	}
	seen := map[string]bool{}
	for i, x := range v {
		x = compact(x, 40)
		k := strings.ToLower(x)
		if x == "" || seen[k] {
			return nil
		}
		seen[k] = true
		v[i] = x
	}
	return v
}

type Ask func(string) (string, error)

func Run(goal, model string, ask Ask, log func(string, ...any)) (Result, error) {
	c, ok := Match(goal)
	if !ok {
		return Result{}, fmt.Errorf("请指定首个品牌 GitLab、GitHub 或 Bitbucket")
	}
	r := Result{Brand: c.Brand, Model: model, Time: time.Now().UTC()}
	if e := r.search(); e != nil {
		return r, fmt.Errorf("公开检索失败：%v", e)
	}
	log("HN 检索命中 %d 条", r.Found)
	good := 0
	for _, link := range c.Pages {
		p := Page{URL: link}
		data, e := fetch(link)
		if e != nil {
			p.Error = e.Error()
		} else {
			p.Title, p.Heading = fields(data)
			if p.Title == "" || p.Heading == "" {
				p.Error = "缺少标题或正文主标题"
			} else {
				good++
			}
		}
		r.Pages = append(r.Pages, p)
	}
	if good == 0 {
		return r, fmt.Errorf("没有可核查的官方页面")
	}
	log("已采集 %d 个官方页面", good)
	for i, q := range Questions {
		p := Probe{Question: q}
		for range 2 {
			s, e := ask(q + " 按推荐优先级仅返回三个不同的平台品牌名，格式为JSON字符串数组，不给理由。")
			if e == nil {
				p.Answers = parse(s)
				if len(p.Answers) == 3 {
					break
				}
			}
		}
		if len(p.Answers) != 3 {
			p.Error = "未取得有效样本"
		}
		r.Probes = append(r.Probes, p)
		log("完成独立盲测 %d / %d", i+1, len(Questions))
	}
	if r.Valid() < 3 {
		return r, fmt.Errorf("有效回答少于三组，不出具结论")
	}
	s, e := ask("针对" + r.Brand + "，仅根据以下单模型盲测结果提出下周一项内容改善和一项复测建议，点明场景。不得虚构引用或变化。限中文120字，不要Markdown。" + r.table())
	if e != nil || strings.TrimSpace(s) == "" {
		return r, fmt.Errorf("模型未生成建议")
	}
	r.Advice = compact(s, 220)
	return r, nil
}
