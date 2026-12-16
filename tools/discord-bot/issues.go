package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/bradleyfalzon/ghinstallation/v2"
	"github.com/google/go-github/v93/github"
)

// IssueKind is what a user is filing.
type IssueKind string

const (
	IssueBug     IssueKind = "bug"
	IssueFeature IssueKind = "feature"
	// IssueCommentKind is a comment on an existing issue the bot filed; see
	// CommentTarget.
	IssueCommentKind IssueKind = "comment"
)

// IssueDraft is an issue the model has written up, or a comment on one,
// waiting for the reporter to confirm it in Discord. Nothing reaches GitHub
// until they do.
type IssueDraft struct {
	Kind IssueKind
	// Title is the new issue's title, or for a comment the title of the
	// issue it is on.
	Title string
	Body  string
	// Number and URL are the issue a comment is on; unset for a new issue.
	Number int
	URL    string
	// Labels are the area and server labels the model chose; see
	// issuelabels.go. The kind's label and GITHUB_ISSUE_LABELS are added
	// when filing.
	Labels []string
}

// Limits keep a draft inside a single Discord embed (title 256, description
// 4096 characters) with room for the footer.
const (
	maxIssueTitle = 200
	maxIssueBody  = 3500
)

// IssueTracker searches and files issues in one GitHub repository.
type IssueTracker struct {
	client       *github.Client
	owner, repo  string
	labels       []string
	bugLabel     string
	featureLabel string
	labelChoices []labelChoice
	// login is the app's own GitHub user, "<app slug>[bot]": the author of
	// the issues it files, and so of the only issues it may comment on.
	login string
}

// NewIssueTracker authenticates as the GitHub App's installation on the
// repository, so issues are filed as "<app name>[bot]" rather than as a
// person. The installation is looked up from the repository unless it is
// configured, which also fails fast if the app is not installed there.
// ghinstallation mints and refreshes the short-lived installation tokens.
func NewIssueTracker(ctx context.Context, cfg *Config) (*IssueTracker, error) {
	appTransport, err := ghinstallation.NewAppsTransport(http.DefaultTransport, cfg.GitHubAppID, cfg.GitHubAppPrivateKey)
	if err != nil {
		return nil, fmt.Errorf("loading the GitHub App private key: %w", err)
	}

	clientOpts := func(transport http.RoundTripper) []github.ClientOptionsFunc {
		opts := []github.ClientOptionsFunc{github.WithTransport(transport), github.WithTimeout(15 * time.Second)}
		if cfg.githubAPIURL != "" {
			opts = append(opts, github.WithURLs(&cfg.githubAPIURL, &cfg.githubAPIURL))
		}
		return opts
	}
	if cfg.githubAPIURL != "" {
		appTransport.BaseURL = strings.TrimSuffix(cfg.githubAPIURL, "/")
	}

	appClient, err := github.NewClient(clientOpts(appTransport)...)
	if err != nil {
		return nil, err
	}
	// The app's slug gives the login its issues are filed under.
	app, _, err := appClient.Apps.Get(ctx, "")
	if err != nil {
		return nil, fmt.Errorf("reading the GitHub App's own details: %w", err)
	}
	if app.GetSlug() == "" {
		return nil, errors.New("the GitHub API returned no slug for the GitHub App")
	}

	installationID := cfg.GitHubInstallationID
	if installationID == 0 {
		installation, _, err := appClient.Apps.GetRepositoryInstallation(ctx, cfg.GitHubOwner, cfg.GitHubRepo)
		if err != nil {
			return nil, fmt.Errorf("finding the GitHub App's installation on %s/%s (is the app installed on that repository?): %w",
				cfg.GitHubOwner, cfg.GitHubRepo, err)
		}
		installationID = installation.GetID()
	}

	client, err := github.NewClient(clientOpts(ghinstallation.NewFromAppsTransport(appTransport, installationID))...)
	if err != nil {
		return nil, err
	}

	return &IssueTracker{
		client:       client,
		owner:        cfg.GitHubOwner,
		repo:         cfg.GitHubRepo,
		labels:       cfg.IssueLabels,
		bugLabel:     cfg.BugLabel,
		featureLabel: cfg.FeatureLabel,
		labelChoices: issueLabelChoices(cfg),
		login:        app.GetSlug() + "[bot]",
	}, nil
}

// IssueSummary is one search hit, as the model sees it.
type IssueSummary struct {
	Number int    `json:"number"`
	Title  string `json:"title"`
	State  string `json:"state"`
	URL    string `json:"url"`
}

// Search returns up to five issues (open or closed) in the repository that
// match the query, so the model can point to an existing report instead of
// drafting a duplicate.
func (t *IssueTracker) Search(ctx context.Context, query string) ([]IssueSummary, error) {
	q := fmt.Sprintf("repo:%s/%s is:issue %s", t.owner, t.repo, query)
	result, _, err := t.client.Search.Issues(ctx, q, &github.SearchOptions{
		PerPage: 5,
	})
	if err != nil {
		return nil, fmt.Errorf("searching GitHub issues: %w", err)
	}
	out := []IssueSummary{}
	for _, issue := range result.Issues {
		out = append(out, IssueSummary{
			Number: issue.GetNumber(),
			Title:  issue.GetTitle(),
			State:  issue.GetState(),
			URL:    issue.GetHTMLURL(),
		})
	}
	return out, nil
}

// Create files the draft and returns the new issue's URL. threadLink is the
// Discord thread it came from. Issues are public, so the reporter is not
// named; the thread shows who it was to anyone in the Discord server, and the
// bot's log records their user ID with the issue URL.
func (t *IssueTracker) Create(ctx context.Context, draft IssueDraft, threadLink string) (string, error) {
	labels := append([]string{}, t.labels...)
	chosen, err := checkLabels(draft.Labels, t.labelChoices)
	if err != nil {
		return "", err
	}
	switch draft.Kind {
	case IssueBug:
		if t.bugLabel != "" {
			labels = append(labels, t.bugLabel)
		}
	case IssueFeature:
		if t.featureLabel != "" {
			labels = append(labels, t.featureLabel)
		}
	}

	labels = append(labels, chosen...)

	body := strings.TrimSpace(draft.Body) + fmt.Sprintf(
		"\n\n---\n_Reported on Discord via the stats bot. Discussion: [Discord thread](%s)_", threadLink)

	issue, _, err := t.client.Issues.Create(ctx, t.owner, t.repo, github.CreateIssueRequest{
		Title:  draft.Title,
		Body:   new(body),
		Labels: labels,
	})
	if err != nil {
		return "", fmt.Errorf("creating GitHub issue: %w", err)
	}
	return issue.GetHTMLURL(), nil
}

// CommentTarget checks that the bot may comment on issue number and returns
// it. Only issues the bot filed itself (from Discord) can be commented on:
// issues people opened on GitHub are theirs to discuss there. The issue must
// be in the configured repository, not a pull request, and not locked.
func (t *IssueTracker) CommentTarget(ctx context.Context, number int) (*github.Issue, error) {
	if number <= 0 {
		return nil, errors.New("number must be a positive issue number")
	}
	repo := t.owner + "/" + t.repo
	issue, _, err := t.client.Issues.Get(ctx, t.owner, t.repo, number)
	switch status := githubStatus(err); {
	case status == http.StatusNotFound:
		return nil, fmt.Errorf("there is no issue #%d in %s", number, repo)
	case status == http.StatusGone:
		return nil, fmt.Errorf("issue #%d in %s was deleted", number, repo)
	case err != nil:
		return nil, fmt.Errorf("reading GitHub issue #%d: %w", number, err)
	}
	switch {
	case !strings.HasSuffix(strings.ToLower(issue.GetRepositoryURL()), "/repos/"+strings.ToLower(repo)):
		return nil, fmt.Errorf("issue #%d was moved out of %s, so it can't be commented on", number, repo)
	case issue.IsPullRequest():
		return nil, fmt.Errorf("#%d is a pull request; only issues filed from Discord can be commented on", number)
	case !strings.EqualFold(issue.GetUser().GetLogin(), t.login):
		return nil, fmt.Errorf("issue #%d wasn't filed from Discord, so the bot can't comment on it; "+
			"only issues the bot filed can be commented on. The user can comment on GitHub themselves: %s", number, issue.GetHTMLURL())
	case issue.GetLocked():
		return nil, fmt.Errorf("issue #%d is locked, so no comments can be added: %s", number, issue.GetHTMLURL())
	}
	return issue, nil
}

// Comment posts the draft as a comment on its issue and returns the
// comment's URL. The issue is checked again first: it may have been locked or
// moved since the draft was written. Like issues, comments don't name the
// reporter and link back to the Discord thread.
func (t *IssueTracker) Comment(ctx context.Context, draft IssueDraft, threadLink string) (string, error) {
	if draft.Kind != IssueCommentKind {
		return "", fmt.Errorf("not a comment draft: %q", draft.Kind)
	}
	if _, err := t.CommentTarget(ctx, draft.Number); err != nil {
		return "", err
	}
	body := strings.TrimSpace(draft.Body) + fmt.Sprintf(
		"\n\n---\n_Posted from Discord via the stats bot. Discussion: [Discord thread](%s)_", threadLink)
	comment, _, err := t.client.Issues.CreateComment(ctx, t.owner, t.repo, draft.Number, github.IssueCommentRequest{Body: body})
	if err != nil {
		return "", fmt.Errorf("commenting on GitHub issue #%d: %w", draft.Number, err)
	}
	return comment.GetHTMLURL(), nil
}
