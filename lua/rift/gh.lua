-- GitHub through the gh CLI, for PR review. Nothing here signs in or keeps a
-- token: gh does that. The host always comes from the repo itself (gh reads
-- the remote), so a GitHub Enterprise repo talks to its own server and a
-- github.com repo to github.com. Every call runs inside a coroutine.
local util = require("rift.util")
local config = require("rift.config")

local M = {}

--- Repo info by repo root: { host, owner, name, slug, url, remote }.
M.repos = {}

local function gh_bin()
  return (config.options.pr or {}).gh or "gh"
end

local function err_of(res)
  local msg = util.first_line(res.stderr ~= "" and res.stderr or res.stdout)
  return (msg:gsub("^gh: ", ""):gsub("^error: ", ""))
end

--- Run gh in `root`. Returns stdout, or nil and an error message.
function M.run(root, args, stdin)
  local bin = gh_bin()
  if vim.fn.executable(bin) ~= 1 then
    return nil, "PR review needs the GitHub CLI (`gh`) on your PATH"
  end
  local cmd = { bin }
  vim.list_extend(cmd, args)
  local res = util.system(cmd, { cwd = root, stdin = stdin, env = { GH_PROMPT_DISABLED = "1", NO_COLOR = "1" } })
  if res.code ~= 0 then
    return nil, err_of(res)
  end
  return res.stdout
end

local function decode(out)
  local ok, data = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
  if not ok then
    return nil, "gh returned something that isn't JSON"
  end
  return data
end

--- `https://host/owner/name` -> host.
local function host_of(url)
  return url and url:match("^%a+://([^/]+)/")
end
M._host_of = host_of

--- The git remote whose URL points at owner/name (case-insensitive), so PR
--- heads are fetched from the same repo gh talks to.
local function remote_for(git, slug)
  local pref = (config.options.pr or {}).remote
  if pref then
    return pref
  end
  local res = git:run({ "remote", "-v" })
  local want = slug:lower()
  local first
  for _, line in ipairs(util.lines(res.stdout)) do
    local name, url = line:match("^(%S+)%s+(%S+)")
    if name then
      first = first or name
      local path = url:lower():gsub("%.git$", ""):gsub("/+$", "")
      if path:sub(-#want - 1) == "/" .. want or path:sub(-#want - 1) == ":" .. want then
        return name
      end
    end
  end
  for _, line in ipairs(util.lines(res.stdout)) do
    if line:match("^origin%s") then
      return "origin"
    end
  end
  return first or "origin"
end

--- Which GitHub repo this checkout is, as gh sees it (gh picks the remote and
--- knows which hosts you're signed in to). Cached per repo root.
---@param git table a git adapter for the repo
---@return table? repo, string? err
function M.repo(git)
  local root = git.root
  if M.repos[root] then
    return M.repos[root]
  end
  local out, err = M.run(root, { "repo", "view", "--json", "nameWithOwner,url" })
  if not out then
    return nil, err
  end
  local data, derr = decode(out)
  if not data then
    return nil, derr
  end
  local host = host_of(data.url)
  local owner, name = (data.nameWithOwner or ""):match("^([^/]+)/(.+)$")
  if not (host and owner) then
    return nil, "gh couldn't tell which GitHub repo this is"
  end
  local repo = { host = host, owner = owner, name = name, slug = owner .. "/" .. name, url = data.url }
  repo.remote = remote_for(git, repo.slug)
  M.repos[root] = repo
  return repo
end

--- gh api against the repo's own host.
---@param repo table from M.repo
---@param args string[] arguments after `gh api --hostname <host>`
---@param body? table JSON request body (sent on stdin)
function M.api(root, repo, args, body)
  local cmd = { "api", "--hostname", repo.host }
  vim.list_extend(cmd, args)
  local stdin
  if body then
    vim.list_extend(cmd, { "--input", "-" })
    stdin = vim.json.encode(body)
  end
  local out, err = M.run(root, cmd, stdin)
  if not out then
    return nil, err
  end
  if vim.trim(out) == "" then
    return {}
  end
  return decode(out)
end

local function graphql(root, repo, query, vars)
  local args = { "graphql", "-f", "query=" .. query }
  for k, v in pairs(vars or {}) do
    vim.list_extend(args, { type(v) == "number" and "-F" or "-f", k .. "=" .. tostring(v) })
  end
  local data, err = M.api(root, repo, args)
  if not data then
    return nil, err
  end
  if data.errors and data.errors[1] then
    return nil, data.errors[1].message or "GitHub returned an error"
  end
  return data.data
end
M.graphql = graphql

local SEARCH_QUERY = [[
query PRSearch($q: String!, $first: Int!) {
  search(query: $q, type: ISSUE, first: $first) {
    issueCount
    nodes {
      ... on PullRequest {
        number title isDraft state body updatedAt
        author { login }
        headRefName baseRefName reviewDecision
      }
    }
  }
}]]

local REVIEW = { APPROVED = "approved", CHANGES_REQUESTED = "changes", REVIEW_REQUIRED = "review" }

--- PRs matching a GitHub search, most recently updated first. `q` is any
--- GitHub search (`is:open author:@me`, `review-requested:@me`, `label:x`,
--- plain words ...); the repo, `is:pr` and the sort are added here. GitHub
--- does the filtering, so this is one request however many PRs the repo has.
---@return table? prs { number, title, author, head_ref, base_ref, draft, state, review, updated_at, body }
---@return string|integer err_or_total total matches on success
function M.search(root, repo, q, limit)
  local query = ("repo:%s is:pr %s sort:updated-desc"):format(repo.slug, vim.trim(q or ""))
  query = query:gsub("%s+", " ")
  limit = math.max(1, math.min(100, limit or (config.options.pr or {}).limit or 50))
  local data, err = graphql(root, repo, SEARCH_QUERY, { q = query, first = limit })
  if not data then
    return nil, err
  end
  local search = data.search or {}
  local out = {}
  for _, p in ipairs(search.nodes or {}) do
    if p.number then -- issues come back as empty nodes
      out[#out + 1] = {
        number = p.number,
        title = p.title or "",
        author = p.author and p.author.login or "ghost",
        head_ref = p.headRefName or "",
        base_ref = p.baseRefName or "",
        draft = p.isDraft == true,
        state = (p.state or "OPEN"):lower(),
        review = REVIEW[p.reviewDecision or ""],
        updated_at = p.updatedAt,
        body = p.body or "",
      }
    end
  end
  return out, search.issueCount or #out
end

local PR_QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      number title url isDraft state body createdAt
      author { login }
      baseRefName headRefName baseRefOid headRefOid
      reviewDecision
      reviewThreads(first: 100) {
        nodes {
          id isResolved isOutdated path line startLine originalLine diffSide startDiffSide
          comments(first: 100) {
            nodes { id databaseId body createdAt author { login } }
          }
        }
      }
      comments(last: 100) {
        nodes { id databaseId body createdAt author { login } }
      }
      reviews(last: 100) {
        nodes { id state body submittedAt author { login } comments { totalCount } }
      }
    }
  }
}]]

--- One PR with its review threads.
function M.pr(root, repo, number)
  local data, err = graphql(root, repo, PR_QUERY, { owner = repo.owner, name = repo.name, number = number })
  if not data then
    return nil, err
  end
  local p = data.repository and data.repository.pullRequest
  if not p then
    return nil, ("no PR #%d in %s"):format(number, repo.slug)
  end
  local threads = {}
  for _, t in ipairs(p.reviewThreads and p.reviewThreads.nodes or {}) do
    local comments = {}
    for _, c in ipairs(t.comments and t.comments.nodes or {}) do
      comments[#comments + 1] = {
        id = c.id,
        db = c.databaseId,
        body = c.body or "",
        author = c.author and c.author.login or "ghost",
        created = c.createdAt,
      }
    end
    threads[#threads + 1] = {
      id = t.id,
      resolved = t.isResolved == true,
      outdated = t.isOutdated == true,
      path = t.path,
      line = t.line,
      start_line = t.startLine,
      side = t.diffSide or "RIGHT",
      comments = comments,
    }
  end
  -- The conversation: comments on the PR itself, and reviews (their summary
  -- and verdict; the code comments they hold are the threads above).
  local comments = {}
  for _, c in ipairs(p.comments and p.comments.nodes or {}) do
    comments[#comments + 1] = {
      id = c.id,
      db = c.databaseId,
      body = c.body or "",
      author = c.author and c.author.login or "ghost",
      created = c.createdAt,
    }
  end
  local reviews = {}
  for _, r in ipairs(p.reviews and p.reviews.nodes or {}) do
    if r.state ~= "PENDING" then
      reviews[#reviews + 1] = {
        id = r.id,
        state = r.state,
        body = r.body or "",
        author = r.author and r.author.login or "ghost",
        created = r.submittedAt,
        count = r.comments and r.comments.totalCount or 0,
      }
    end
  end
  return {
    number = p.number,
    title = p.title or "",
    created = p.createdAt,
    comments = comments,
    reviews = reviews,
    url = p.url,
    draft = p.isDraft == true,
    state = p.state,
    body = p.body or "",
    author = p.author and p.author.login or "ghost",
    viewer = data.viewer and data.viewer.login,
    base_ref = p.baseRefName,
    head_ref = p.headRefName,
    base = p.baseRefOid,
    head = p.headRefOid,
    decision = p.reviewDecision,
    threads = threads,
  }
end

--- Submit a review with its inline comments in one go.
---@param review { event: string, body: string, commit: string, comments: table[] }
function M.submit(root, repo, number, review)
  local comments = {}
  for _, c in ipairs(review.comments or {}) do
    local item = { path = c.path, body = c.body, line = c.line, side = c.side }
    if c.start_line and c.start_line ~= c.line then
      item.start_line = c.start_line
      item.start_side = c.side
    end
    comments[#comments + 1] = item
  end
  local body = { event = review.event, commit_id = review.commit, comments = comments }
  if review.body and review.body ~= "" then
    body.body = review.body
  end
  return M.api(root, repo, { "--method", "POST", ("repos/%s/pulls/%d/reviews"):format(repo.slug, number) }, body)
end

--- Reply to a thread (by its first comment's database id).
function M.reply(root, repo, number, comment_db, text)
  return M.api(root, repo, { "--method", "POST", ("repos/%s/pulls/%d/comments/%d/replies"):format(repo.slug, number, comment_db) }, { body = text })
end

--- A comment on the PR itself (its conversation, not a line of code).
function M.comment(root, repo, number, text)
  return M.api(root, repo, { "--method", "POST", ("repos/%s/issues/%d/comments"):format(repo.slug, number) }, { body = text })
end

local RESOLVE = "mutation($id: ID!) { resolveReviewThread(input: { threadId: $id }) { thread { isResolved } } }"
local UNRESOLVE = "mutation($id: ID!) { unresolveReviewThread(input: { threadId: $id }) { thread { isResolved } } }"

function M.set_resolved(root, repo, thread_id, resolved)
  return graphql(root, repo, resolved and RESOLVE or UNRESOLVE, { id = thread_id })
end

-- Issues ---------------------------------------------------------------------

local ISSUE_SEARCH = [[
query IssueSearch($q: String!, $first: Int!) {
  search(query: $q, type: ISSUE, first: $first) {
    issueCount
    nodes {
      ... on Issue {
        number title state stateReason body updatedAt
        author { login }
        comments { totalCount }
        labels(first: 10) { nodes { name } }
      }
    }
  }
}]]

local function labels_of(x)
  local out = {}
  for _, l in ipairs(x.labels and x.labels.nodes or {}) do
    out[#out + 1] = l.name
  end
  return out
end

--- "COMPLETED" -> "completed", "NOT_PLANNED" -> "not planned".
local function reason_of(r)
  return r and r ~= "" and (r:lower():gsub("_", " ")) or nil
end

--- Issues matching a GitHub search, most recently updated first; like
--- M.search but with `is:issue`, so PRs stay out.
---@return table? issues { number, title, author, state, reason, labels, comments, updated_at, body }
---@return string|integer err_or_total total matches on success
function M.search_issues(root, repo, q, limit)
  local query = ("repo:%s is:issue %s sort:updated-desc"):format(repo.slug, vim.trim(q or ""))
  query = query:gsub("%s+", " ")
  limit = math.max(1, math.min(100, limit or (config.options.pr or {}).limit or 50))
  local data, err = graphql(root, repo, ISSUE_SEARCH, { q = query, first = limit })
  if not data then
    return nil, err
  end
  local search = data.search or {}
  local out = {}
  for _, x in ipairs(search.nodes or {}) do
    if x.number then
      out[#out + 1] = {
        number = x.number,
        title = x.title or "",
        author = x.author and x.author.login or "ghost",
        state = (x.state or "OPEN"):lower(),
        reason = reason_of(x.stateReason),
        labels = labels_of(x),
        comments = x.comments and x.comments.totalCount or 0,
        updated_at = x.updatedAt,
        body = x.body or "",
      }
    end
  end
  return out, search.issueCount or #out
end

local ISSUE_QUERY = [[
query IssueView($owner: String!, $name: String!, $number: Int!) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    issue(number: $number) {
      number title url state stateReason body createdAt
      author { login }
      labels(first: 20) { nodes { name } }
      assignees(first: 10) { nodes { login } }
      comments(last: 100) {
        totalCount
        nodes { id databaseId body createdAt author { login } }
      }
    }
  }
}]]

--- One issue with its comments (the newest 100).
function M.issue(root, repo, number)
  local data, err = graphql(root, repo, ISSUE_QUERY, { owner = repo.owner, name = repo.name, number = number })
  if not data then
    return nil, err
  end
  local x = data.repository and data.repository.issue
  if not x then
    return nil, ("no issue #%d in %s"):format(number, repo.slug)
  end
  local comments = {}
  for _, c in ipairs(x.comments and x.comments.nodes or {}) do
    comments[#comments + 1] = {
      id = c.id,
      db = c.databaseId,
      body = c.body or "",
      author = c.author and c.author.login or "ghost",
      created = c.createdAt,
    }
  end
  local assignees = {}
  for _, a in ipairs(x.assignees and x.assignees.nodes or {}) do
    assignees[#assignees + 1] = a.login
  end
  return {
    number = x.number,
    title = x.title or "",
    url = x.url,
    state = (x.state or "OPEN"):lower(),
    reason = reason_of(x.stateReason),
    body = x.body or "",
    created = x.createdAt,
    author = x.author and x.author.login or "ghost",
    viewer = data.viewer and data.viewer.login,
    labels = labels_of(x),
    assignees = assignees,
    comments = comments,
    total_comments = x.comments and x.comments.totalCount or #comments,
  }
end

--- Close an issue ("completed" or "not_planned") or reopen it (reason nil).
function M.set_issue_state(root, repo, number, reason)
  local body = reason and { state = "closed", state_reason = reason } or { state = "open" }
  return M.api(root, repo, { "--method", "PATCH", ("repos/%s/issues/%d"):format(repo.slug, number) }, body)
end

return M
