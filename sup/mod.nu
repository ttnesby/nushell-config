# module sup - supplerende stønad: lokalt testmiljø for su-se-bakover + su-se-framover
#
# Hver bakover-worktree har eget compose-prosjekt og egen Postgres (egne data og migreringer).
# Bare én kan ha port 5432 om gangen, så `sup up` stopper de andre (volumene beholdes).
#
#   sup up [bakover] [framover]   docker + backend + frontend fra valgte worktrees
#          [--pdf stub|bygger|begge]   PDF-oppsett for backend (standard bygger)
#   sup down                      stopp alt (volumene beholdes)
#   sup status                    hva kjører, og fra hvilken worktree
#   sup wt [--pr]                 worktrees i begge repo
#   sup clean [--force]           Postgres-volumer fra slettede bakover-worktrees
#   sup doctor                    sjekk verktøy og innlogging
#   sup backend|frontend|pdfgen start|stop
#   sup db dump|truncate|psql|backup|restore|grant
#
# PDF lokalt: pdf-bygger (8082) ligger i bakover sin docker-compose og starter med Postgres.
# su-pdfgen (8081) startes med `sup pdfgen start`, eller av `sup up --pdf begge`.
# --pdf setter PDFBYGGER_LOCAL og PDFGEN_LOCAL på backend-prosessen og overstyrer .env.

use ./helpers.nu *
export use ./db.nu

# Start docker, backend og frontend. Worktree velges med query, der du står, eller fzf.
export def up [
    bakover?: string    # query for bakover-worktree
    framover?: string   # query for framover-worktree
    --no-app            # bare docker, ikke backend/frontend
    --no-wait           # ikke vent på at backend/frontend svarer
    --pdf: string = 'bygger'    # PDF-oppsett: stub, bygger eller begge (begge starter også su-pdfgen)
] {
    check-pdf $pdf
    let b = (pick-worktree $BAKOVER $bakover)
    let f = (pick-worktree $FRAMOVER $framover)

    docker-up-bakover $b
    docker-up-framover $f
    if $pdf == 'begge' { pdfgen start }

    if not $no_app {
        backend start $b --pdf $pdf
        frontend start $f
        if not $no_wait {
            print 'Venter på frontend og backend (Gradle kan bruke noen minutter, Ctrl+C avbryter ventingen)'
            wait-for 'frontend' 120 { (listener $PORTS.bff) != null }
            if $pdf == 'begge' { wait-for 'su-pdfgen' 600 { (listener $PORTS.pdfgen) != null } }
            wait-for 'backend' 600 { (listener $PORTS.backend) != null }
            print 'Klar: http://localhost:3000'
        }
    }
    status
}

# Stopp backend, frontend, su-pdfgen og docker for begge repo. Volumene beholdes.
export def down [
    --keep-docker   # stopp bare backend/frontend
] {
    backend stop
    frontend stop
    if not $keep_docker {
        pdfgen stop
        compose-projects $BAKOVER | where Status =~ 'running' | each {|p|
            print $"Stopper ($p.Name)"
            docker compose -p $p.Name down
        }
        print $"Stopper ($FRAMOVER)"
        docker compose -p $FRAMOVER down
    }
    status
}

# Hva kjører lokalt, og fra hvilken worktree.
export def status [] {
    let db = (db-container)
    let docker_dir = {|name|
        docker ps --filter $"name=^($name)$" --format '{{.Label "com.docker.compose.project.working_dir"}}' | str trim
    }
    let proc_dir = {|port| listener $port | if $in == null { '' } else { cwd-of $in } }
    let pdfbygger_dir = (
        docker ps --filter 'label=com.docker.compose.service=pdf-bygger' --format '{{.Label "com.docker.compose.project.working_dir"}}'
        | lines | get -o 0 | default ''
    )
    # su-pdfgen monterer <worktree>/data, så kilden er mappen over
    let pdfgen_dir = (
        pdfgen-container | if $in == null { '' } else {
            docker inspect $in --format '{{range .Mounts}}{{.Source}}{{end}}' | str trim | path dirname
        }
    )
    let backend_dir = (do $proc_dir $PORTS.backend)
    let backend_note = if $backend_dir == '' { '' } else {
        $"pdf: (backend-pdf | default '.env/ukjent')"
    }

    [
        [service port source note];
        [postgres $PORTS.postgres (if $db == null { '' } else { $db.project }) '']
        [pdf-bygger $PORTS.pdfbygger $pdfbygger_dir '']
        [su-pdfgen $PORTS.pdfgen $pdfgen_dir '']
        [mock-oauth2-server $PORTS.oauth (do $docker_dir mock-oauth2-server) '']
        [wonderwall $PORTS.wonderwall (do $docker_dir wonderwall) '']
        [backend $PORTS.backend $backend_dir $backend_note]
        [bff $PORTS.bff (do $proc_dir $PORTS.bff) '']
        [vite $PORTS.vite (do $proc_dir $PORTS.vite) '']
    ]
    | insert up {|r| $r.source != '' }
    | update source {|r| $r.source | str replace ($env.HOME | path join 'gitHub' 'navikt' '') '' }
    | move up --after service
}

# Worktrees i bakover og framover, med det som kjører merket.
export def wt [
    --pr    # vis åpne PR-er for branchene (gh)
] {
    let db = (db-container)
    let fe = (listener $PORTS.bff | if $in == null { '' } else { cwd-of $in })

    [$BAKOVER $FRAMOVER] | each {|repo|
        let prs = if $pr {
            gh pr list -R $"navikt/($repo)" --author '@me' --json headRefName,number,isDraft,url | from json
        } else { [] }

        worktrees $repo | each {|w|
            let running = if $repo == $BAKOVER {
                $db != null and (compose-project $w.path) == $db.project
            } else { $fe == $w.path }
            let p = ($prs | where headRefName == $w.branch | get -o 0)
            {
                repo: $repo
                branch: $w.branch
                running: $running
                pr: (if $p == null { '' } else { $"#($p.number)(if $p.isDraft { ' draft' } else { '' })" })
                path: $w.path
            }
        }
    }
    | flatten
    | if $pr { $in } else { reject pr }
}

# Postgres-volumer fra bakover-worktrees som ikke finnes lenger. Dry-run som standard; --force sletter.
export def clean [
    --force     # slett volumene (og evt. containere/nettverk fra samme prosjekt)
] {
    let existing = (worktrees $BAKOVER | each {|w| compose-project $w.path })
    let orphans = (
        docker volume ls --filter label=com.docker.compose.volume=supstonad-db-local --format '{{.Name}}|{{.Label "com.docker.compose.project"}}'
        | lines
        | parse '{volume}|{project}'
        | where project not-in $existing
        | insert created {|v| docker volume inspect $v.volume --format '{{.CreatedAt}}' | into datetime }
    )

    if ($orphans | is-empty) {
        print 'Ingenting å rydde.'
        return
    }
    if not $force {
        print 'Dry-run — ville slettet (kjør med --force for å utføre):'
        return ($orphans | select project created volume)
    }

    for o in $orphans {
        print $"Sletter ($o.project) og volumet ($o.volume)"
        docker compose -p $o.project down
        docker volume rm $o.volume
    }
    print 'Ferdig.'
}

# Sjekk verktøy, innlogging og kubeconfig som `sup` trenger.
export def doctor [] {
    let tool = {|cmd, fix| { check: $cmd, ok: (which $cmd | is-not-empty), fix: $fix } }
    let account = (^gcloud config get account | complete | get stdout | str trim)
    let contexts = (^kubectl config get-contexts -o name | complete | get stdout | lines)

    [
        (do $tool docker 'installer OrbStack')
        (do $tool fzf 'brew install fzf')
        (do $tool nais 'brew install nais/tap/nais')
        (do $tool gcloud 'brew install --cask gcloud-cli')
        (do $tool kubectl 'brew install kubectl')
        (do $tool gke-gcloud-auth-plugin 'gcloud components install gke-gcloud-auth-plugin, og google-cloud-sdk/bin på PATH (env.nu)')
        (do $tool pg_dump 'brew install libpq, og libpq/bin på PATH (env.nu)')
        (do $tool pg_isready 'brew install libpq, og libpq/bin på PATH (env.nu)')
        { check: 'gcloud-innlogging', ok: (($account | is-not-empty) and (gcloud-login-valid)), fix: 'nais auth login' }
        { check: $'kubeconfig ($DEV.env)', ok: ($DEV.env in $contexts), fix: 'nais kubeconfig' }
    ]
    | update fix {|r| if $r.ok { '' } else { $r.fix } }
}

# Start backend (LocalApplicationWithTestdata via Gradle) i ny iTerm-fane.
export def "backend start" [
    worktree?: string   # path eller query for bakover-worktree
    --pdf: string       # PDF-oppsett: stub, bygger eller begge. Uten flagget bestemmer .env.
] {
    check-pdf $pdf
    let dir = if $worktree != null and ($worktree | path exists) { $worktree | path expand } else { pick-worktree $BAKOVER $worktree }
    let pid = (listener $PORTS.backend)
    if $pid != null {
        let from = (cwd-of $pid)
        if $from == $dir { print $"Backend kjører allerede fra ($from)"; return }
        error make { msg: $"Port ($PORTS.backend) brukes allerede av ($from). Kjør `sup backend stop` først." }
    }
    let db = (require-db)
    if (compose-project $dir) != $db.project {
        print $"Advarsel: Postgres på ($PORTS.postgres) tilhører ($db.project), ikke denne worktreen."
    }
    start-backend $dir $pdf
}

# Stopp backend (prosessen på port 8080, også når den er startet fra IntelliJ).
export def "backend stop" [] {
    stop-backend | ignore
}

# Start frontend (`npm start`) i ny iTerm-fane. Lenker .env og kjører `npm run install:all` ved behov.
export def "frontend start" [
    worktree?: string   # path eller query for framover-worktree
] {
    let dir = if $worktree != null and ($worktree | path exists) { $worktree | path expand } else { pick-worktree $FRAMOVER $worktree }
    let pid = (listener $PORTS.bff)
    if $pid != null {
        let from = (cwd-of $pid)
        if $from == $dir { print $"Frontend kjører allerede fra ($from)"; return }
        error make { msg: $"Port ($PORTS.bff) brukes allerede av ($from). Kjør `sup frontend stop` først." }
    }

    # .env er ikke sjekket inn; en ny worktree låner hovedklonens
    let env_file = ($dir | path join '.env')
    let main_env = (main-clone $FRAMOVER | path join '.env')
    if not ($env_file | path exists) and ($main_env | path exists) {
        print $"Lenker ($env_file) -> ($main_env)"
        ^ln -s $main_env $env_file
    }

    # BFF-en har egne avhengigheter i server/; install:all installerer begge (se README i framover)
    let installert = ['node_modules' 'server/node_modules'] | all {|d| $dir | path join $d | path exists }
    let cmd = if $installert { 'mise exec -- npm start' } else { 'mise exec -- npm run install:all; mise exec -- npm start' }
    print $"Starter frontend fra ($dir) i iTerm-fanen 'sup frontend': ($cmd)"
    iterm-run frontend $dir $cmd
}

# Stopp frontend (hele `npm start`-gruppen: nodemon, tsx og vite) og lukk fanen.
export def "frontend stop" [] {
    let pid = (listener $PORTS.bff) | default (listener $PORTS.vite)
    if $pid == null {
        print 'Frontend kjører ikke'
    } else {
        let pgid = (^ps -o pgid= -p $pid | str trim | into int)
        let leader = (^ps -o command= -p $pgid | str trim)
        print $"Stopper frontend \((cwd-of $pid)\)"
        if ($leader | str starts-with 'npm') {
            ^kill -TERM -- $"-($pgid)"
        } else {
            kill $pid
        }
        wait-for 'frontend stopp' 30 { (listener $PORTS.bff) == null and (listener $PORTS.vite) == null }
    }
    iterm-close frontend
}

# Start su-pdfgen (`run_development.sh`: bygger imaget og kjører på 8081) i ny iTerm-fane.
# Uten argument: su-pdfgen-worktreen du står i, ellers hovedklonen.
export def "pdfgen start" [
    worktree?: string   # path eller query for su-pdfgen-worktree
] {
    let dir = if $worktree != null and ($worktree | path exists) {
        $worktree | path expand
    } else if $worktree != null {
        pick-worktree $PDFGEN $worktree
    } else {
        here-worktree $PDFGEN | default (main-clone $PDFGEN)
    }
    if (pdfgen-container) != null {
        print 'su-pdfgen kjører allerede (`sup status` viser fra hvilken worktree)'
        return
    }
    let pid = (listener $PORTS.pdfgen)
    if $pid != null {
        error make { msg: $"Port ($PORTS.pdfgen) brukes allerede av (cwd-of $pid). Stopp den først." }
    }
    print $"Starter su-pdfgen fra ($dir) i iTerm-fanen 'sup pdfgen' \(bygger imaget først\)"
    iterm-run pdfgen $dir './run_development.sh'
}

# Stopp su-pdfgen-containeren og lukk fanen.
export def "pdfgen stop" [] {
    let id = (pdfgen-container)
    if $id == null {
        print 'su-pdfgen kjører ikke'
    } else {
        print 'Stopper su-pdfgen'
        docker stop $id | ignore
    }
    iterm-close pdfgen
}

# Intern: Postgres for valgt worktree; stopper andre bakover-prosjekter som vil ha samme port.
def docker-up-bakover [dir: path] {
    let project = (compose-project $dir)
    compose-projects $BAKOVER | where Name != $project and Status =~ 'running' | each {|p|
        print $"Stopper ($p.Name) \(holder port ($PORTS.postgres)\)"
        docker compose -p $p.Name down
    }
    let file = ($dir | path join 'docker-compose.yml')
    print $"Starter Postgres for ($project)"
    docker compose -f $file up -d --wait
    # en container opprettet mens porten var opptatt kan kjøre uten portbinding
    if (docker compose -f $file port postgres $PORTS.postgres | complete | get stdout | str trim | is-empty) {
        print 'Postgres mangler portbinding, gjenoppretter containeren'
        docker compose -f $file up -d --wait --force-recreate
    }
}

# Intern: mock-oauth2-server og Wonderwall fra valgt framover-worktree.
def docker-up-framover [dir: path] {
    print $"Starter mock-oauth2-server og Wonderwall fra ($dir)"
    docker compose -f ($dir | path join 'docker-compose.yml') up -d --wait
}
