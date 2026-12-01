#include "present.h"
#include "platform.h"
#include "text.h"
#include <cstdlib>
#include <cwchar>

wchar_t StatusLetter(wchar_t st) {
    switch (st) {
    case L'?': return L'U';  // untracked
    case L'U': return L'C';  // conflict
    case L'T': return L'M';  // type change
    default: return st;
    }
}

const Ref* HeadRef(const RepoData& d) {
    for (const Ref& r : d.refs)
        if (r.head && r.kind == RefKind::Local) return &r;
    return nullptr;
}

static const StashEntry* StashOf(const RepoData& d, const Commit& c) {
    if (!(c.flags & CF_STASH) || c.stash < 0 || c.stash >= (int32_t)d.stashes.size()) return nullptr;
    return &d.stashes[(size_t)c.stash];
}

std::wstring CommitSubject(const RepoData& d, const Commit& c) {
    if (const StashEntry* s = StashOf(d, c)) return s->message;
    return Widen(d.Subject(c));
}

std::wstring CommitMeta(const RepoData& d, const Commit& c) {
    const StashEntry* s = StashOf(d, c);
    return (s ? s->name : d.authors[c.author].name) + L" · " + FormatRelative(c.authorTime) + L" · ";
}

std::wstring LabelText(const RepoData& d, const Label& L) {
    // With a single remote, a remote branch alone shows its branch name: the cloud icon says where it is.
    if (!L.local && L.remote && d.remotes.size() <= 1 && L.ref >= 0) return d.refs[(size_t)L.ref].branch;
    return L.text;
}

std::wstring HistorySubtitle(const RepoData& d, int64_t fetchedAt) {
    std::wstring s = !d.headBranch.empty() ? d.headBranch : d.detached ? L"HEAD detached at " + d.headOid.Hex(7) : L"no commits yet";
    s += L" · " + Plural(d.commits.size() - d.stashes.size(), L"commit", L"commits");
    const int64_t fetched = std::max(d.fetchTime, fetchedAt);
    if (!d.remotes.empty() && fetched > 0) s += L" · fetched " + FormatRelative(fetched);
    return s;
}

// The folder's name says the branch already: "feature", or "<anything>-feature" ("Mangrove-fix-typo" for fix/typo).
static bool NameSaysBranch(const std::wstring& folder, const std::wstring& branch) {
    std::wstring b = branch;
    for (wchar_t& c : b)
        if (c < 32 || wcschr(L"/\\:*?\"<>|", c)) c = L'-';
    const std::wstring name = ToLower(folder), want = ToLower(b);
    if (name == want || name == ToLower(branch)) return true;
    return name.size() > want.size() && name.compare(name.size() - want.size(), want.size(), want) == 0 && name[name.size() - want.size() - 1] == L'-';
}

std::wstring WorktreeNote(const Worktree& w) {
    if (w.prunable) return L"missing";
    std::wstring s = w.bare                 ? std::wstring(L"bare")
                     : !w.branch.empty()    ? (NameSaysBranch(w.Name(), w.branch) ? std::wstring() : w.branch)
                     : w.head.IsZero()      ? std::wstring()
                                            : w.head.Hex(7);
    if (w.locked) s += s.empty() ? L"locked" : L" · locked";
    return s;
}

std::wstring WorktreeTip(const Worktree& w) {
    std::wstring s = w.path;
    if (w.prunable) s += L"\nThe folder is gone: remove the worktree to forget it.";
    else if (w.bare) s += L"\nThe repository, without a working tree";
    else if (!w.branch.empty()) s += L"\nOn " + w.branch;
    else if (!w.head.IsZero()) s += L"\nHEAD detached at " + w.head.Hex(7);
    if (w.locked) s += w.lockReason.empty() ? std::wstring(L"\nLocked") : L"\nLocked: " + w.lockReason;
    if (w.current) s += L"\nOpen here";
    return s;
}

std::wstring WipSummary(const RepoData& d, const WorkStatus* st) {
    std::wstring s;
    if (st) {
        if (!st->unstaged.empty()) s = FormatCount(st->unstaged.size()) + L" unstaged";
        if (!st->staged.empty()) s += (s.empty() ? L"" : L" · ") + FormatCount(st->staged.size()) + L" staged";
    }
    if (!d.headBranch.empty()) s += (s.empty() ? L"on " : L" · on ") + d.headBranch;
    return s;
}

std::wstring LineDelta(int32_t added, int32_t deleted) {
    std::wstring s;
    if (added > 0) s = L"+" + std::to_wstring(added);
    if (deleted > 0) s += (s.empty() ? L"−" : L" −") + std::to_wstring(deleted);
    return s;
}

std::wstring FilesSummary(const CommitDetails& det) {
    std::wstring s = Plural(det.files.size(), L"file", L"files");
    if (det.added || det.deleted) s += L" · +" + std::to_wstring(det.added) + L" −" + std::to_wstring(det.deleted);
    return s;
}

std::wstring CommitterNote(const RepoData& d, const Commit& c, const CommitDetails& det) {
    if (!det.ok || StashOf(d, c)) return L"";
    if (det.committer == d.authors[c.author].name && std::llabs(det.commitTime - c.authorTime) <= 120) return L"";
    return L"Committed by " + det.committer + L" · " + FormatDateLong(det.commitTime);
}

std::wstring CommitButtonLabel(size_t staged, bool amend) {
    const std::wstring files = Plural(staged, L"file", L"files");
    if (amend) return staged ? L"Amend previous commit with " + files : std::wstring(L"Amend previous commit");
    return staged ? L"Commit " + files : std::wstring(L"Stage files to commit");
}

std::wstring SearchStatus(const RepoSession& s) {
    if (!s.Searching() || !s.graph) return L"";
    if (s.searchCount == 0) return L"No results";
    const int32_t k = s.MatchOrdinal();  // the selected match among all of them, in history order
    return k ? std::to_wstring(k) + L" of " + FormatCount((size_t)s.searchCount) : Plural((size_t)s.searchCount, L"match", L"matches");
}

std::wstring CommitMessage(const RepoSession& s, int32_t commit) {
    if (!s.data || commit < 0 || commit >= (int32_t)s.data->commits.size()) return L"";
    const Commit& c = s.data->commits[(size_t)commit];
    if (s.details && s.details->ok && s.details->id == c.id && !StashOf(*s.data, c)) {
        std::wstring m = s.details->summary;
        if (!s.details->body.empty()) m += L"\n\n" + s.details->body;
        return m;
    }
    return CommitSubject(*s.data, c);
}

std::wstring DiffWhere(const DiffState& m) {
    return m.req.section == 1 ? L"unstaged" : m.req.section == 2 ? L"staged" : m.req.commit.Hex(7);
}

std::wstring DiffNotice(const DiffState& m) {
    const FileDiff* d = m.diff.get();
    if (!d) return L"Loading diff…";
    if (!d->ok) return d->error.empty() ? std::wstring(L"The diff could not be loaded.") : d->error;
    if (d->binary) return d->newFile ? L"Binary file added." : d->deletedFile ? L"Binary file deleted." : L"Binary file changed.";
    if (!d->lines.empty()) return L"";
    if (!d->modeChange.empty()) return L"Only the file mode changed: " + d->modeChange;
    return d->newFile ? L"New empty file." : d->deletedFile ? L"Empty file deleted." : L"No changes.";
}

// ---------------------------------------------------------------- questions

Prompt PushRejectedPrompt() {
    Prompt p;
    p.title = L"Push rejected";
    p.message = L"The remote branch has commits that your local branch does not have.\n\n"
                L"Pull them first, or force push to replace the remote branch with yours. "
                L"Force push uses --force-with-lease, so it stops if someone else pushed in the meantime.";
    p.buttons = { L"Pull", L"Force push", L"Cancel" };
    p.danger = 1;
    return p;
}

Prompt DropStashPrompt(const StashEntry& s) {
    Prompt p;
    p.title = L"Delete stash?";
    p.message = L"“" + s.message + L"” (" + s.name + L") will be deleted. This can't be undone.";
    p.buttons = { L"Delete", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    return p;
}

Prompt DiscardPrompt(const FileChange& f) {
    Prompt p;
    p.title = L"Discard changes?";
    if (f.submodule)
        p.message = L"The submodule “" + f.path + L"” checks out the commit this repository records for it again. The changes inside "
                    L"it are kept: if they are in the way, nothing changes.";
    else if (f.NestedRepository())
        p.message = L"“" + f.path.substr(0, f.path.size() - 1) + L"” is a Git repository of its own that this one doesn't track: it "
                    L"will be deleted from the disk, with its history. This can't be undone.";
    else
        p.message = f.status == L'?' ? L"“" + f.path + L"” is not tracked by Git, so it will be deleted from the disk. This can't be undone."
                                     : L"Your unstaged changes to “" + f.path + L"” will be lost. This can't be undone.";
    p.buttons = { L"Discard", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    return p;
}

Prompt RevertPrompt(const RepoData& d, int32_t commit) {
    const Commit& c = d.commits[(size_t)commit];
    const std::wstring where = d.headBranch.empty() ? std::wstring(L"the detached HEAD") : L"'" + d.headBranch + L"'";
    Prompt p;
    p.title = L"Revert this commit?";
    p.message = L"A new commit on " + where + L" will undo the changes of “" + Widen(d.Subject(c)) + L"” (" + c.id.Hex(7) + L")." +
                (c.parentCount > 1 ? L"\n\nThis is a merge: the changes it brought in from the merged branch are undone." : L"");
    p.buttons = { L"Revert", L"Cancel" };
    return p;
}

static const Ref* RefOf(const RepoData& d, int i, RefKind kind) {
    return i >= 0 && i < (int)d.refs.size() && d.refs[(size_t)i].kind == kind ? &d.refs[(size_t)i] : nullptr;
}

Prompt DeleteBranchPrompt(const RepoSession& s, const std::wstring& localName, const std::wstring& remoteName) {
    Prompt p;
    p.buttons = { L"Delete", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    if (!s.data) return p;
    const RepoData& d = *s.data;
    const int local = localName.empty() ? -1 : FindRef(d, RefKind::Local, localName);
    const int remote = remoteName.empty() ? -1 : FindRef(d, RefKind::Remote, remoteName);
    const Ref* loc = RefOf(d, local, RefKind::Local);
    const Ref* rem = RefOf(d, remote, RefKind::Remote);
    std::vector<int> going;
    if (loc) going.push_back(local);
    if (rem) going.push_back(remote);
    if (loc && rem) {
        p.title = L"Delete “" + loc->name + L"” and “" + rem->name + L"”?";
        p.message = L"The local branch is deleted, and the branch on " + rem->remote + L" too, for everyone who uses that remote.";
    } else if (loc) {
        p.title = L"Delete the branch “" + loc->name + L"”?";
        const Ref* stays = RefOf(d, s.PairOf(local).remote, RefKind::Remote);
        p.message = stays ? L"The local branch is deleted; " + stays->name + L" stays on the remote." : std::wstring(L"The local branch is deleted.");
    } else if (rem) {
        p.title = L"Delete the branch “" + rem->name + L"”?";
        p.message = L"“" + rem->branch + L"” is deleted from " + rem->remote + L", for everyone who uses that remote.";
        if (const Ref* stays = RefOf(d, s.PairOf(remote).local, RefKind::Local)) p.message += L" Your local branch " + stays->name + L" stays.";
    }
    const int32_t only = s.CommitsOnlyOn(going);
    const std::wstring commits = only == 1 ? std::wstring(L"1 commit is") : FormatCount((size_t)std::max(0, only)) + L" commits are";
    if (only > 0 && !rem) p.message += L"\n\n" + commits + L" on no other branch or tag: Undo brings the branch back.";
    else if (only > 0) p.message += L"\n\n" + commits + L" on no other branch or tag: " + (only == 1 ? L"it" : L"they") + L" will be lost. This can't be undone.";
    else if (rem) p.message += L" This can't be undone.";
    return p;
}

std::vector<DeleteChoice> DeleteChoices(const RepoSession& s, int ref) {
    std::vector<DeleteChoice> out;
    if (!s.data) return out;
    const RepoData& d = *s.data;
    const BranchPair pair = s.PairOf(ref);
    const Ref* loc = RefOf(d, pair.local, RefKind::Local);
    const Ref* rem = RefOf(d, pair.remote, RefKind::Remote);
    const bool canGo = loc && !loc->head && loc->worktree < 0;  // git keeps a branch checked out, here or in another worktree
    if (loc) out.push_back({ L"Delete " + loc->name, loc->name, L"", canGo });
    if (rem) out.push_back({ L"Delete " + rem->name, L"", rem->name, true });
    if (loc && rem) out.push_back({ L"Delete " + loc->name + L" and " + rem->name, loc->name, rem->name, canGo });
    return out;
}

std::vector<PushTagChoice> PushTagChoices(const RepoSession& s, int32_t commit, int ref) {
    std::vector<PushTagChoice> out;
    if (!s.data) return out;
    const RepoData& d = *s.data;
    std::vector<std::wstring> tags;
    if (const Ref* own = RefOf(d, ref, RefKind::Tag)) tags.push_back(own->name);  // it can be on a commit not loaded
    if (auto it = d.labels.find(commit); it != d.labels.end())
        for (const Label& L : it->second)
            if (L.tag && std::find(tags.begin(), tags.end(), L.text) == tags.end()) tags.push_back(L.text);
    std::vector<std::wstring> remotes = d.remotes;
    std::stable_partition(remotes.begin(), remotes.end(), [](const std::wstring& r) { return r == L"origin"; });
    for (const std::wstring& tag : tags)
        for (const std::wstring& remote : remotes)
            if (out.size() < 6) out.push_back({ tag, remote });
    return out;
}

Prompt RemoveWorktreePrompt(const RepoSession& s, int i) {
    Prompt p;
    p.buttons = { L"Remove", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    if (!s.data || i < 0 || i >= (int)s.data->worktrees.size()) return p;
    const RepoData& d = *s.data;
    const Worktree& w = d.worktrees[(size_t)i];
    p.title = L"Remove the worktree “" + w.Name() + L"”?";
    if (w.prunable) {
        p.message = L"Its folder, " + w.path + L", is gone already: Git forgets the worktree";
        p.message += w.branch.empty() ? std::wstring(L".") : L", and " + w.branch + L" can be checked out elsewhere again.";
        int gone = 0;
        for (const Worktree& x : d.worktrees) gone += x.prunable && !x.locked;
        if (gone > 1) p.message += L" The other worktrees whose folder is gone are forgotten too.";
        return p;
    }
    p.message = L"Its folder, " + w.path + L", is deleted from the disk.";
    if (!w.branch.empty()) p.message += L" The branch " + w.branch + L" stays.";
    else if (w.commit < 0 && !d.headOnly && !w.head.IsZero())
        p.message += L"\n\nIts HEAD is detached at " + w.head.Hex(7) + L", a commit no branch or tag has here: it will be hard to find afterwards.";
    return p;
}

Prompt WorktreeChangesPrompt(const std::wstring& path) {
    Prompt p;
    p.title = L"Remove the worktree “" + BaseName(path) + L"” with its changes?";
    p.message = L"It has changes that aren't committed, or files Git doesn't track. They are deleted with its folder, " + path +
                L". This can't be undone.";
    p.buttons = { L"Remove anyway", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    return p;
}

std::wstring AutoFetchHelp() {
    return L"When Mangrove comes to the front, the remotes of the repository on screen are fetched if the last fetch is more than "
           L"5 minutes old. Quietly: nothing asks for a password, and a failure only waits for the next time.";
}

std::wstring WorktreeFolderHelp(const RepoSession& s, int ref, int32_t commit) {
    return L"Choose where the worktree goes: Mangrove makes the folder “" + s.NewWorktreeName(ref, commit) + L"” in it.";
}

Prompt RemoveAccountPrompt(const Account& a) {
    Prompt p;
    p.title = std::wstring(L"Remove the ") + InfoOf(a.forge).name + L" account " + a.login + L"?";
    p.message = L"Mangrove forgets the account and deletes its token from " + SecretStoreName() + L". The token stays valid on " + a.Host() +
                L": revoke it there if you no longer need it.";
    p.buttons = { L"Remove", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    return p;
}

// ---------------------------------------------------------------- settings

const std::vector<std::wstring>& PullModeLabels() {
    static const std::vector<std::wstring> labels = { L"Merge (fast-forward if possible)", L"Fast-forward only", L"Rebase" };
    return labels;
}

std::wstring PullModeHelp() {
    return L"How Pull brings in the commits of the upstream branch. Uncommitted changes are set aside and put back afterwards.";
}

std::wstring AccountsIntro() {
    return L"Connect your accounts to clone your repositories, and to fetch, pull and push without being asked for a password or an "
           L"SSH key: Mangrove uses an account for every remote on its server, https:// and git@ addresses alike. Each token is kept in " +
           SecretStoreName() + L", never in Mangrove's files, and is sent only to its own server.";
}

std::wstring TrustedHelp() {
    return L"Repositories in these folders belong to another user account; Mangrove opens them anyway (git's safe.directory, for "
           L"Mangrove only). Folders are added with “Trust” when Mangrove can't open a repository.";
}

Prompt DiscardPatchPrompt(const PatchJob& job, const std::wstring& path) {
    const bool hunk = job.what == L"hunk";
    Prompt p;
    p.title = hunk ? L"Discard this hunk?" : job.what == L"line" ? L"Discard this line?" : L"Discard these lines?";
    p.message = (hunk ? std::wstring(L"The changes of this hunk in “") : L"Your changes on the selected " + job.what + L" of “") + path +
                L"” will be lost. This can't be undone.";
    p.buttons = { L"Discard", L"Cancel" };
    p.defaultButton = 1;
    p.danger = 0;
    return p;
}
