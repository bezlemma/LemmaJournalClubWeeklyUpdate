using HTTP, JSON3, EzXML
using Gumbo, Cascadia
using Dates, TimeZones
isdefined(@__MODULE__, :GreenAuthors) || include(joinpath(@__DIR__, "green_authors.jl"))
using .GreenAuthors
isdefined(@__MODULE__, :PaperKind) || include(joinpath(@__DIR__, "paper_kind.jl"))
using .PaperKind

# ─── Configuration ───────────────────────────────────────────────────────────

const DAYS_BACK = 7
const CONFIGURED_WINDOW_END_DATE = let raw = strip(get(ENV, "WINDOW_END_DATE", get(ENV, "EDITION_ID", "")))
    isempty(raw) ? nothing : try
        Date(raw)
    catch
        error("WINDOW_END_DATE must use YYYY-MM-DD format, received '$raw'.")
    end
end
const WINDOW_END_DATE = something(CONFIGURED_WINDOW_END_DATE, Date(DateTime(now(tz"UTC"), UTC)))
# Most feeds expose only a calendar date, not a trustworthy publication time.
# Use the previous Monday-to-Monday calendar boundary so a paper dated exactly
# seven days ago is not lost merely because its source represented it at 00:00.
const OLDEST_PUBLICATION_DATE = WINDOW_END_DATE - Day(DAYS_BACK)
const OLDEST_DATE = ZonedDateTime(DateTime(OLDEST_PUBLICATION_DATE), tz"UTC")

const ARXIV_CATEGORIES = ["physics.bio-ph", "cond-mat.soft"]
const BIORXIV_COLLECTION = "biophysics"
const ARXIV_USER_AGENT = get(ENV, "ARXIV_USER_AGENT", "LemmaJournalClubWeeklyUpdate/1.0")
const ARXIV_MIN_REQUEST_INTERVAL_SECS = 3.5
const ARXIV_DEBUG = get(ENV, "ARXIV_DEBUG", "0") == "1"
const ARXIV_MAX_BACKOFF_SECS = something(tryparse(Int, get(ENV, "ARXIV_MAX_BACKOFF_SECS", "20")), 20)
const ARXIV_MODE = lowercase(strip(get(ENV, "ARXIV_MODE", "auto")))
const BIORXIV_MODE = lowercase(strip(get(ENV, "BIORXIV_MODE", "auto")))
const BIORXIV_MAX_BACKOFF_SECS = something(tryparse(Int, get(ENV, "BIORXIV_MAX_BACKOFF_SECS", "20")), 20)
const BIORXIV_DEBUG = get(ENV, "BIORXIV_DEBUG", "0") == "1"
const BIORXIV_CONNECT_TIMEOUT_SECS = something(tryparse(Int, get(ENV, "BIORXIV_CONNECT_TIMEOUT_SECS", "10")), 10)
const BIORXIV_MAX_TOTAL_SECS = something(tryparse(Float64, get(ENV, "BIORXIV_MAX_TOTAL_SECS", "120")), 120.0)
const BIORXIV_MAX_PAGES = something(tryparse(Int, get(ENV, "BIORXIV_MAX_PAGES", "100")), 100)
const API_READ_TIMEOUT_SECS = something(tryparse(Int, get(ENV, "API_READ_TIMEOUT_SECS", "30")), 30)
const RSS_MAX_RETRIES = something(tryparse(Int, get(ENV, "RSS_MAX_RETRIES", "3")), 3)
const MIN_ABSTRACT_CHARS = something(tryparse(Int, get(ENV, "MIN_ABSTRACT_CHARS", "80")), 80)
const FETCH_WARNINGS_FILE = "fetch_warnings.json"
const FETCH_WARNINGS = String[]

publication_date_utc(dt::ZonedDateTime)::Date = Date(DateTime(dt, UTC))
publication_is_in_window(dt::ZonedDateTime)::Bool =
    OLDEST_PUBLICATION_DATE <= publication_date_utc(dt) <= WINDOW_END_DATE

# Journal Feed Configuration
# group: :include_all / :section_filter / :green_filter
const JOURNAL_FEEDS = [
    (url="http://feeds.rsc.org/rss/sm", name="Soft Matter", group=:include_all, section_filter=nothing),
    (url="https://www.cell.com/biophysj/inpress.rss", name="Biophysical Journal", group=:include_all, section_filter=nothing),
    (url="https://feeds.aps.org/rss/tocsec/PRE-Biologicalphysics.xml", name="Physical Review E", group=:include_all, section_filter=nothing),
    (url="https://feeds.aps.org/rss/tocsec/PRL-SoftMatterBiologicalandInterdisciplinaryPhysics.xml", name="PRL", group=:include_all, section_filter=nothing),
    (url="https://feeds.aps.org/rss/recent/prx.xml", name="PRX", group=:include_all, section_filter=nothing),
    (url="https://feeds.aps.org/rss/recent/prxlife.xml", name="PRX Life", group=:include_all, section_filter=nothing),
    (url="https://feeds.aps.org/rss/recent/prresearch.xml", name="PRR", group=:include_all, section_filter=nothing),
    (url="https://www.nature.com/subjects/biophysics.rss", name="Nature", group=:include_all, section_filter=nothing),
    # Nature subject feeds catch relevant cross-journal papers without ingesting broad journal feeds.
    (url="https://www.nature.com/subjects/microscopy.rss", name="Nature Microscopy", group=:include_all, section_filter=nothing),
    (url="https://www.nature.com/subjects/mechanotransduction.rss", name="Nature Mechanotransduction", group=:include_all, section_filter=nothing),
    (url="https://www.nature.com/subjects/motility.rss", name="Nature Motility", group=:include_all, section_filter=nothing),
    (url="https://www.nature.com/subjects/morphogenesis.rss", name="Nature Morphogenesis", group=:include_all, section_filter=nothing),
    (url="https://www.nature.com/subjects/systems-biology.rss", name="Nature Systems Biology", group=:include_all, section_filter=nothing),
    (url="https://www.pnas.org/action/showFeed?type=searchTopic&taxonomyCode=topic&tagCodeOr=biophys-bio&tagCodeOr=biophys-phys", name="PNAS", group=:include_all, section_filter=nothing),
    (url="https://academic.oup.com/rss/site_6448/4114.xml", name="PNAS NEXUS", group=:section_filter, section_filter="Biophysics"),
    (url="https://journals.plos.org/plosone/search/feed/atom?sortOrder=DATE_NEWEST_FIRST&filterJournals=PLoSONE&unformattedQuery=subject%3A%22biophysics%22", name="PLOS ONE", group=:include_all, section_filter=nothing),
    (url="https://www.science.org/rss/express.xml", name="Science", group=:section_filter, section_filter="Biophysics"),

    # Optica Publishing Group feeds are broad, so keep them behind the local green prefilter.
    (url="https://opg.optica.org/rss/optica_feed.xml", name="Optica", group=:green_filter, section_filter=nothing),
    (url="https://opg.optica.org/rss/boe_feed.xml", name="Biomedical Optics Express", group=:green_filter, section_filter=nothing),
    (url="https://opg.optica.org/rss/ome_feed.xml", name="Optical Materials Express", group=:green_filter, section_filter=nothing),
    (url="https://opg.optica.org/rss/opex_feed.xml", name="Optics Express", group=:green_filter, section_filter=nothing),
    (url="https://opg.optica.org/rss/ol_feed.xml", name="Optics Letters", group=:green_filter, section_filter=nothing),
    (url="https://opg.optica.org/rss/ao_feed.xml", name="Applied Optics", group=:green_filter, section_filter=nothing),
    (url="https://opg.optica.org/rss/prj_feed.xml", name="Photonics Research", group=:green_filter, section_filter=nothing),

    (url="https://www.cell.com/cell/current.rss", name="Cell", group=:green_filter, section_filter=nothing),
    (url="https://www.cell.com/iscience/inpress.rss", name="iScience", group=:green_filter, section_filter=nothing),
    # eLife's public site RSS endpoint now rejects automated requests. Their
    # official Observer service exposes the same publication data as RSS.
    (url="https://prod--observer.elifesciences.org/report/latest-articles-by-subject.rss?subject=physics-living-systems", name="eLife", group=:include_all, section_filter=nothing),
    (url="https://www.molbiolcell.org/action/showFeed?type=etoc&feed=rss&jc=mboc", name="MBoC", group=:green_filter, section_filter=nothing),
    
    # Company of Biologists Feeds:
    (url="https://journals.biologists.com/rss/site_1000007/1000006.xml", name="Journal of Cell Science", group=:green_filter, section_filter=nothing),
    (url="https://journals.biologists.com/rss/site_1000005/1000005.xml", name="Development", group=:green_filter, section_filter=nothing),
    (url="https://journals.biologists.com/rss/site_1000009/1000007.xml", name="Journal of Experimental Biology", group=:green_filter, section_filter=nothing),

    # Additional cell biology / biophysics-adjacent journals:
    (url="https://www.nature.com/ncb.rss", name="Nature Cell Biology", group=:green_filter, section_filter=nothing),
    (url="https://www.cell.com/current-biology/inpress.rss", name="Current Biology", group=:green_filter, section_filter=nothing),
    (url="https://rupress.org/rss/site_1000001/LatestArticles_1000003.xml", name="Journal of Cell Biology", group=:green_filter, section_filter=nothing),
    # Springer currently serves a browser challenge from its nominal RSS URL.
    # EMBO is therefore fetched from Europe PMC as a structured primary source.
    (url="", name="EMBO Journal", group=:green_filter, section_filter=nothing),
]

# Journals without RSS feeds — queried via CrossRef ISSN
const CROSSREF_JOURNAL_ISSNS = [
    (issn="1949-3592", name="Cytoskeleton"),
]

# Independent verification for journals whose primary Crossref query returns no
# records. A valid empty response from both services confirms a genuinely quiet
# week; an unavailable or contradictory backup still fails closed.
const CROSSREF_JOURNAL_EUROPEPMC_BACKUP_ISSNS = Dict(
    "Cytoskeleton" => "1949-3592",
)

# Independent journal backups used only when a primary RSS feed exhausts its
# retries. Europe PMC supplies structured publication metadata and abstracts,
# which lets us apply the same research/article and green-list filters without
# silently accepting a title-only result.
const JOURNAL_EUROPEPMC_BACKUP_ISSNS = Dict(
    "PNAS" => "0027-8424",
    "Biophysical Journal" => "0006-3495",
    "Cell" => "0092-8674",
    "iScience" => "2589-0042",
    "Current Biology" => "0960-9822",
)
const JOURNAL_EUROPEPMC_PRIMARY_ISSNS = Dict(
    "EMBO Journal" => "0261-4189",
)
const JOURNAL_CROSSREF_BACKUP_ISSNS = Dict(
    "PNAS" => "1091-6490",
    # Crossref indexes current EMBO papers under the electronic ISSN.
    "EMBO Journal" => "1460-2075",
)
# The PNAS RSS feed is subject-specific; ISSN searches cover the whole journal.
# Apply the same broad relevance prefilter used for other general journals.
const JOURNAL_STRUCTURED_GROUPS = Dict("PNAS" => :green_filter)
const EUROPEPMC_API_URL = "https://www.ebi.ac.uk/europepmc/webservices/rest/search"
const EUROPEPMC_MAX_RETRIES = 3

const APS_SOURCES = Set(["PRL", "PRX", "PRX Life", "Physical Review E", "PRR"])
const RSC_SOURCES = Set(["Soft Matter"])
const OPTICA_SOURCES = Set([
    "Optica",
    "Biomedical Optics Express",
    "Optical Materials Express",
    "Optics Express",
    "Optics Letters",
    "Applied Optics",
    "Photonics Research",
])

const CROSSREF_MAILTO = "lemma@princeton.edu"

# Browser-like headers for web scraping
const BROWSER_HEADERS = [
    "User-Agent" => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    "Accept" => "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
    "Accept-Language" => "en-US,en;q=0.9",
    "Accept-Encoding" => "gzip, deflate, br",
    "Connection" => "keep-alive",
    "Upgrade-Insecure-Requests" => "1",
    "Sec-Fetch-Dest" => "document",
    "Sec-Fetch-Mode" => "navigate",
    "Sec-Fetch-Site" => "none",
    "Sec-Fetch-User" => "?1",
    "Cache-Control" => "max-age=0",
]

const RSS_HEADERS = [
    "User-Agent" => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    "Accept" => "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
    "Accept-Language" => "en-US,en;q=0.9",
    "Referer" => "https://www.google.com/",
]

# ─── Paper struct ────────────────────────────────────────────────────────────

mutable struct Paper
    source::String
    title::String
    authors::String
    link::String
    abstract::String
    images::Vector{String}
    date::ZonedDateTime
    doi::Union{String,Nothing}
end

Paper(; source="", title="", authors="", link="", abstract_text="",
      images=String[], date=now(tz"UTC"), doi=nothing) =
    Paper(source, title, authors, link, abstract_text, images, date, doi)

function normalize_title_identity(title::AbstractString)::String
    title_without_markup = replace(String(title), r"(?is)<[^>]*>" => " ")
    title_without_entities = replace(title_without_markup, r"(?i)&(?:[a-z]+|#\d+|#x[0-9a-f]+);" => " ")
    return String(filter(c -> isletter(c) || isdigit(c), lowercase(title_without_entities)))
end

function paper_identity_keys(title::AbstractString, link::AbstractString, doi)::Set{String}
    keys = Set{String}()

    normalized_title = normalize_title_identity(title)
    isempty(normalized_title) || push!(keys, "title:$normalized_title")

    for raw_doi in (doi === nothing ? "" : string(doi), String(link))
        normalized_doi = normalize_doi(raw_doi)
        normalized_doi === nothing || push!(keys, "doi:$normalized_doi")
    end

    normalized_link = lowercase(strip(link))
    normalized_link = replace(normalized_link, r"^<|>$" => "")
    normalized_link = replace(normalized_link, r"#.*$" => "")
    normalized_link = replace(normalized_link, r"/+$" => "")
    isempty(normalized_link) || push!(keys, "link:$normalized_link")

    arxiv_match = match(r"arxiv\.org/(?:abs|pdf)/([^/?#]+)"i, link)
    if arxiv_match !== nothing
        arxiv_id = replace(lowercase(arxiv_match.captures[1]), r"\.pdf$" => "")
        arxiv_id = replace(arxiv_id, r"v\d+$" => "")
        push!(keys, "arxiv:$arxiv_id")
    end

    return keys
end

paper_identity_keys(p::Paper)::Set{String} = paper_identity_keys(p.title, p.link, p.doi)

"""Load only papers actually selected for earlier emails, not rejected candidates."""
function previously_sent_paper_keys(dir::AbstractString="TrainingData")::Set{String}
    keys = Set{String}()
    isdir(dir) || return keys
    configured_decision_file = strip(get(ENV, "DECISION_FILE", ""))
    current_decision_file = isempty(configured_decision_file) ?
        "filter_decisions_$(Dates.format(WINDOW_END_DATE, "yyyy-mm-dd")).jsonl" :
        basename(configured_decision_file)

    for filename in readdir(dir; join=true)
        occursin(r"filter_decisions_\d{4}-\d{2}-\d{2}\.jsonl$", filename) || continue
        basename(filename) == current_decision_file && continue
        for line in eachline(filename)
            isempty(strip(line)) && continue
            record = try
                JSON3.read(line)
            catch
                continue
            end
            lowercase(string(get(record, :label, ""))) in ("featured", "regular") || continue
            union!(keys, paper_identity_keys(
                string(get(record, :title, "")),
                string(get(record, :link, "")),
                get(record, :doi, nothing),
            ))
        end
    end
    return keys
end

# ─── Helper: parse HTML text ────────────────────────────────────────────────

"""Get text content from an HTML string, stripping all tags."""
function html_to_text(html::AbstractString)
    isempty(html) && return ""
    doc = Gumbo.parsehtml(html)
    return text(doc.root)
end



# ─── Load whitelists ────────────────────────────────────────────────────────

function load_list(filename::String)::Vector{String}
    isfile(filename) || (println("Warning: $filename not found."); return String[])
    lines = readlines(filename)
    return filter(!isempty, strip.(lines))
end

const FETCH_GREEN_ENTRIES = read_green_authors(joinpath(@__DIR__, "greenauthors.txt"))
const GREEN_ORCIDS = [(id, first(a.names)) for a in FETCH_GREEN_ENTRIES for id in a.ids]
const FETCH_GREEN_INDEX = author_index(FETCH_GREEN_ENTRIES)

const GREEN_KEYWORDS = load_list("greenkeywords.txt")

# ─── Filtering ───────────────────────────────────────────────────────────────

const EXCLUDE_TERMS = [
    "review", "perspective", "editorial", "correction", "comment", "highlight",
    "news", "erratum", "author correction", "publisher correction",
    "profile", "q&a", "inner workings", "front matter", "core concepts", "opinion",
    "retraction", "spotlight", "in this issue", "table of contents"
]

# Title patterns that indicate a software/pipeline paper rather than a biophysics study.
# Matched as regexes against lowercase title.
const SOFTWARE_PIPELINE_TITLE_PATTERNS = [
    r"\b(pipeline|workflow|toolkit|toolbox|software package|software tool)\b",
    r"\b(web server|web application|web-based tool|web tool|database for)\b",
    r"\b(python package|r package|julia package|bioinformatics tool)\b",
]

const NON_RESEARCH_TYPES = [
    "briefing", "commentary", "perspective", "editorial", "news", "interview", "author summary", "correction", "erratum", "review"
]

function is_research_article(title::AbstractString, summary::AbstractString="";
                             article_type::AbstractString="", subtype::AbstractString="")::Bool
    isempty(nonpaper_reason(title; article_type, subtype)) || return false
    tl = lowercase(title)
    any(t -> occursin(t, tl), EXCLUDE_TERMS) && return false
    any(pat -> occursin(pat, tl), SOFTWARE_PIPELINE_TITLE_PATTERNS) && return false
    if !isempty(article_type)
        atl = lowercase(article_type)
        if any(t -> occursin(t, atl), NON_RESEARCH_TYPES)
            println("    - Filtered out non-research type: $article_type")
            return false
        end
    end
    return true
end

function matches_green_filter(authors_str::AbstractString, title::AbstractString, summary::AbstractString)::Bool
    !isempty(matching_authors(FETCH_GREEN_INDEX, authors_str; allow_initials=true)) && return true
    text_to_search = lowercase(title * " " * summary)
    for kw in GREEN_KEYWORDS
        occursin(lowercase(kw), text_to_search) && return true
    end
    return false
end

# ─── Scrape metadata from article page ──────────────────────────────────────

function scrape_metadata(url::AbstractString; abstract_only=false)
    try
        # Cookie jar needed for Nature.com's idp.nature.com cookie gate
        jar = HTTP.Cookies.CookieJar()
        resp = HTTP.get(url; headers=BROWSER_HEADERS, readtimeout=30, status_exception=false,
                        redirect=true, cookies=jar)
        resp.status != 200 && return nothing, nothing, nothing, nothing

        body = String(resp.body)
        doc = Gumbo.parsehtml(body)

        # Authors — try multiple strategies
        authors = String[]

        # Strategy 1: citation_author meta tags (most journals)
        for n in eachmatch(Selector("meta[name=\"citation_author\"]"), doc.root)
            c = getattr(n, "content", "")
            !isempty(c) && push!(authors, c)
        end

        # Strategy 2: DC.creator meta tags
        if isempty(authors)
            for n in eachmatch(Selector("meta[name=\"DC.creator\"]"), doc.root)
                c = getattr(n, "content", "")
                !isempty(c) && push!(authors, strip(c))
            end
        end

        # Strategy 3: JSON-LD structured data (Nature uses this)
        if isempty(authors)
            for script_node in eachmatch(Selector("script[type=\"application/ld+json\"]"), doc.root)
                json_text = text(script_node)
                isempty(json_text) && continue
                try
                    ld = JSON3.read(json_text)
                    # Check mainEntity.author (Nature's format)
                    main_entity = get(ld, :mainEntity, nothing)
                    author_list = main_entity !== nothing ? get(main_entity, :author, nothing) : get(ld, :author, nothing)
                    if author_list !== nothing && isa(author_list, AbstractVector)
                        for a in author_list
                            name = isa(a, AbstractDict) ? get(a, :name, "") : string(a)
                            name = strip(string(name))
                            !isempty(name) && push!(authors, name)
                        end
                    end
                catch
                    # JSON parsing failed, continue
                end
                !isempty(authors) && break
            end
        end

        # Nature's social description can be a short teaser rather than the abstract.
        abstract_text = join(strip.(text.(eachmatch(Selector("#Abs1-content p"), doc.root))), " ")
        for attr_pair in [("name", "citation_abstract"), ("name", "DC.description"), ("property", "og:description")]
            !isempty(abstract_text) && break
            abstract_only && attr_pair == ("property", "og:description") && break
            nodes = eachmatch(Selector("meta[$(attr_pair[1])=\"$(attr_pair[2])\"]"), doc.root)
            for n in nodes
                c = getattr(n, "content", "")
                if !isempty(c)
                    abstract_text = strip(c)
                    break
                end
            end
            !isempty(abstract_text) && break
        end

        # Abstract fallback: JSON-LD description (Nature)
        if isempty(abstract_text) && !abstract_only
            for script_node in eachmatch(Selector("script[type=\"application/ld+json\"]"), doc.root)
                json_text = text(script_node)
                isempty(json_text) && continue
                try
                    ld = JSON3.read(json_text)
                    main_entity = get(ld, :mainEntity, nothing)
                    desc = main_entity !== nothing ? get(main_entity, :description, "") : get(ld, :description, "")
                    desc = strip(string(desc))
                    if !isempty(desc) && length(desc) > 50
                        abstract_text = desc
                        break
                    end
                catch
                end
            end
        end

        # Article type
        article_type = ""
        for aname in ["citation_article_type", "dc.Type", "article:section"]
            nodes = eachmatch(Selector("meta[name=\"$aname\"]"), doc.root)
            for n in nodes
                c = getattr(n, "content", "")
                if !isempty(c)
                    article_type = strip(c)
                    break
                end
            end
            !isempty(article_type) && break
        end

        # DOI
        doi = nothing
        for aname in ["citation_doi", "dc.Identifier", "DC.identifier", "DC.Identifier"]
            nodes = eachmatch(Selector("meta[name=\"$aname\"]"), doc.root)
            for n in nodes
                c = getattr(n, "content", "")
                parsed = normalize_doi(c)
                if parsed !== nothing
                    doi = parsed
                    break
                end
            end
            doi !== nothing && break
        end

        return (isempty(authors) ? nothing : authors),
               (isempty(abstract_text) ? nothing : abstract_text),
               (isempty(article_type) ? nothing : article_type),
               doi
    catch e
        println("  Warning: Metadata scraping failed for $url: $e")
        return nothing, nothing, nothing, nothing
    end
end

# ─── Abstract cleaners ──────────────────────────────────────────────────────

function clean_aps_abstract(summary::AbstractString)
    images = String[]
    isempty(summary) && return "", images

    doc = Gumbo.parsehtml(summary)

    # Extract image URLs
    for img in eachmatch(Selector("img"), doc.root)
        src = getattr(img, "src", "")
        if !isempty(src)
            startswith(src, "//") && (src = "https:" * src)
            push!(images, src)
        end
    end

    # Extract from <p> tags
    p_nodes = eachmatch(Selector("p"), doc.root)
    if !isempty(p_nodes)
        abstract_text = join([text(p) for p in p_nodes], " ")
    else
        abstract_text = text(doc.root)
    end

    abstract_text = strip(abstract_text)

    # Remove "Author(s): ..." prefix
    abstract_text = replace(abstract_text, r"^Author\(s\):.*?(?=\S{20,})"s => "")
    # Remove trailing journal citation
    abstract_text = replace(abstract_text, r"\[Phys\.\s*Rev\..*$" => "")
    abstract_text = replace(abstract_text, r"\[PRX\s+Life.*$" => "")

    return strip(abstract_text), images
end

function clean_biorxiv_abstract(abstract_text::AbstractString)
    isempty(abstract_text) && return abstract_text
    markers = ["TOC Graphic", "Graphical Abstract", "O_FIG O_LINKSMALLFIG", "O_FIG\nO_LINKSMALLFIG"]
    for marker in markers
        idx = findfirst(marker, abstract_text)
        if idx !== nothing && first(idx) > 1
            abstract_text = strip(abstract_text[1:first(idx)-1])
        end
    end
    return abstract_text
end

function clean_rsc_abstract(summary::AbstractString)
    images = String[]
    isempty(summary) && return "", "", images

    doc = Gumbo.parsehtml(summary)

    # Extract GA images
    for img in eachmatch(Selector("img"), doc.root)
        src = getattr(img, "src", "")
        if !isempty(src) && occursin("ImageService/image/GA", src)
            startswith(src, "//") && (src = "https:" * src)
            startswith(src, "http://") && (src = replace(src, "http://" => "https://"; count=1))
            push!(images, src)
        end
    end

    # Parse div blocks — find the content div with authors + abstract
    abstract_text = ""
    authors_str = ""

    for div in eachmatch(Selector("div"), doc.root)
        txt = strip(text(div))
        # Skip metadata divs
        (startswith(txt, "Soft Matter") || startswith(txt, "Nanoscale")) && continue
        (occursin("Open Access", txt) && length(txt) < 50) && continue
        (occursin("Creative Commons", txt) || occursin("licensed under", txt)) && continue

        # Split on line breaks — first segment is authors, rest is abstract
        segments = filter(!isempty, strip.(split(txt, "\n")))
        if length(segments) >= 2
            segments = filter(s -> !occursin("The content of this RSS Feed", s) &&
                                   !occursin("To cite this article before page numbers", s), segments)
            if !isempty(segments)
                authors_str = segments[1]
                abstract_text = join(segments[2:end], " ")
            end
        end
    end

    return abstract_text, authors_str, images
end

function clean_optica_abstract(summary::AbstractString)
    isempty(summary) && return ""
    abstract_text = summary

    # Optica RSS descriptions often start with "Author, Author<br/>Abstract..."
    abstract_text = replace(abstract_text, r"(?is)^.*?<br\s*/?>" => "")
    abstract_text = replace(abstract_text, r"(?is)<br\s*/?>.*$" => "")

    if occursin(r"<[A-Za-z/][^>]*>", abstract_text)
        abstract_text = html_to_text(abstract_text)
    end

    # Drop the trailing journal citation block, e.g. "[Opt. Mater. Express 16, 1440-1453 (2026)]".
    abstract_text = replace(abstract_text, r"\s*\[[^\]]+\]\s*$" => "")
    return strip(replace(abstract_text, r"\s+" => " "))
end

# ─── CrossRef metadata lookup ────────────────────────────────────────────────

function fetch_crossref_metadata(doi::AbstractString)
    isempty(doi) && return nothing, nothing
    doi = replace(doi, "doi:" => "")
    doi = strip(doi)
    try
        resp = HTTP.get("https://api.crossref.org/works/$doi"; readtimeout=10, status_exception=false)
        resp.status != 200 && return nothing, nothing

        data = JSON3.read(String(resp.body))
        msg = get(data, :message, nothing)
        msg === nothing && return nothing, nothing

        # Authors
        authors = String[]
        for a in get(msg, :author, [])
            given = get(a, :given, "")
            family = get(a, :family, "")
            if !isempty(given) && !isempty(family)
                push!(authors, "$given $family")
            elseif !isempty(family)
                push!(authors, family)
            end
        end

        # Abstract
        abstract_text = string(get(msg, :abstract, ""))
        if !isempty(abstract_text)
            abstract_text = replace(abstract_text, r"<[^>]+>" => "")
            abstract_text = strip(abstract_text)
        end

        return (isempty(authors) ? nothing : authors),
               (isempty(abstract_text) ? nothing : abstract_text)
    catch e
        println("  Warning: CrossRef lookup failed for $doi: $e")
        return nothing, nothing
    end
end

function crossref_date_candidates(item)::Vector{ZonedDateTime}
    candidates = ZonedDateTime[]
    for key in [:published, Symbol("published-online"), Symbol("published-print"),
                :posted, :issued, :created, :deposited, :indexed]
        block = get(item, key, nothing)
        block === nothing && continue
        date_parts = get(block, Symbol("date-parts"), nothing)
        date_parts === nothing && continue
        isempty(date_parts) && continue
        parts = first(date_parts)
        isempty(parts) && continue
        yr = Int(parts[1])
        mo = length(parts) >= 2 ? Int(parts[2]) : 1
        dy = length(parts) >= 3 ? Int(parts[3]) : 1
        try
            push!(candidates, ZonedDateTime(DateTime(yr, mo, dy), tz"UTC"))
        catch
        end
    end
    return candidates
end

function crossref_effective_date(item)
    candidates = crossref_date_candidates(item)
    isempty(candidates) && return nothing

    now_utc = now(tz"UTC")
    non_future = filter(dt -> dt <= now_utc, candidates)
    isempty(non_future) && return nothing
    return minimum(non_future)
end

# ─── XML helper: get text content of a child element ────────────────────────

function xml_child_text(node::EzXML.Node, tag::String; ns::Union{String,Nothing}=nothing)
    for child in eachelement(node)
        cname = EzXML.nodename(child)
        # Handle namespaced tags like "dc:creator"
        if cname == tag || endswith(cname, ":$tag") || cname == split(tag, ":")[end]
            return strip(nodecontent(child))
        end
    end
    return ""
end

function xml_child_texts(node::EzXML.Node, tag::String)
    results = String[]
    for child in eachelement(node)
        cname = EzXML.nodename(child)
        if cname == tag || endswith(cname, ":$tag") || cname == split(tag, ":")[end]
            push!(results, strip(nodecontent(child)))
        end
    end
    return results
end

function xml_child_attr(node::EzXML.Node, tag::String, attr::String)
    for child in eachelement(node)
        cname = EzXML.nodename(child)
        if cname == tag || endswith(cname, ":$tag")
            return strip(EzXML.nodecontent(child)), getattr_xml(child, attr, "")
        end
    end
    return "", ""
end

function getattr_xml(node::EzXML.Node, attr::String, default::String="")
    try
        return node[attr]
    catch
        return default
    end
end

function clean_author_name(raw::AbstractString)::String
    s = strip(raw)
    isempty(s) && return ""

    # Common eLife RSS pattern: "email@domain (Author Name)".
    m = match(r"^[^@\s]+@[^@\s]+\s+\((.+)\)$", s)
    if m !== nothing
        s = strip(m.captures[1])
    end

    # Remove any residual email addresses.
    s = replace(s, r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}" => "")

    # Remove extra wrappers/spaces left after cleanup.
    s = strip(replace(s, r"^\((.+)\)$" => s"\1"))
    s = replace(s, r"\s+" => " ")
    return strip(s)
end

# ─── RSS Feed Fetching ───────────────────────────────────────────────────────

"""Parse a date string from an RSS/Atom feed entry."""
function parse_feed_date(node::EzXML.Node)
    for tag in ["published", "pubDate", "updated", "dc:date", "date"]
        d = xml_child_text(node, tag)
        if !isempty(d)
            # Try multiple date formats
            for fmt in [
                dateformat"e, d u y H:M:S Z",     # RSS: Mon, 01 Jan 2026 00:00:00 GMT
                dateformat"y-m-dTH:M:SZ",          # Atom: 2026-01-01T00:00:00Z
                dateformat"y-m-dTH:M:S+00:00",     # Atom with offset
                dateformat"y-m-d",                   # Simple date
            ]
                try
                    dt = DateTime(replace(d, r"\s+[A-Z]{3,4}$" => ""), fmt)
                    return ZonedDateTime(dt, tz"UTC")
                catch
                end
            end
            # Fallback: try Julia's built-in parser
            try
                # Handle "Mon, 01 Jan 2026 00:00:00 GMT" style
                m = match(r"(\d{1,2})\s+(\w{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})", d)
                if m !== nothing
                    months = Dict("Jan"=>1,"Feb"=>2,"Mar"=>3,"Apr"=>4,"May"=>5,"Jun"=>6,
                                  "Jul"=>7,"Aug"=>8,"Sep"=>9,"Oct"=>10,"Nov"=>11,"Dec"=>12)
                    day = parse(Int, m.captures[1])
                    mon = get(months, m.captures[2], 1)
                    yr = parse(Int, m.captures[3])
                    hr = parse(Int, m.captures[4])
                    mn = parse(Int, m.captures[5])
                    sc = parse(Int, m.captures[6])
                    return ZonedDateTime(DateTime(yr, mon, day, hr, mn, sc), tz"UTC")
                end
                # Handle ISO 8601 with timezone offset
                m2 = match(r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})", d)
                if m2 !== nothing
                    yr = parse(Int, m2.captures[1])
                    mo = parse(Int, m2.captures[2])
                    dy = parse(Int, m2.captures[3])
                    hr = parse(Int, m2.captures[4])
                    mn = parse(Int, m2.captures[5])
                    sc = parse(Int, m2.captures[6])
                    return ZonedDateTime(DateTime(yr, mo, dy, hr, mn, sc), tz"UTC")
                end
            catch
            end
        end
    end
    return nothing
end

"""Extract all RSS/Atom entries from parsed XML, handling both RSS and Atom formats."""
function extract_feed_entries(xmldoc::EzXML.Document)
    root_el = EzXML.root(xmldoc)
    entries = EzXML.Node[]

    # Atom format: <feed><entry>...</entry></feed>
    # RSS format: <rss><channel><item>...</item></channel></rss>
    for node in EzXML.eachelement(root_el)
        nname = EzXML.nodename(node)
        if nname == "entry"
            push!(entries, node)
        elseif nname == "channel"
            for child in EzXML.eachelement(node)
                EzXML.nodename(child) == "item" && push!(entries, child)
            end
        end
    end

    # Also check root directly for items (some RSS feeds)
    if isempty(entries)
        for node in EzXML.eachelement(root_el)
            EzXML.nodename(node) == "item" && push!(entries, node)
        end
    end

    return entries
end

"""Get link from an RSS/Atom entry."""
function get_entry_link(entry::EzXML.Node)
    # Atom: <link href="..."/>
    for child in eachelement(entry)
        if EzXML.nodename(child) == "link"
            href = getattr_xml(child, "href", "")
            !isempty(href) && return href
            # RSS: <link>text</link>
            t = strip(nodecontent(child))
            !isempty(t) && return t
        end
    end
    # Fallback: guid
    guid = xml_child_text(entry, "guid")
    return guid
end

const DOI_PATTERN = r"10\.\d{4,9}/[-._;()/:A-Za-z0-9]+"

function normalize_doi(raw::AbstractString)::Union{String,Nothing}
    s = strip(raw)
    isempty(s) && return nothing
    s = replace(s, r"(?i)^https?://(dx\.)?doi\.org/" => "")
    s = replace(s, r"(?i)^doi:\s*" => "")
    m = match(DOI_PATTERN, s)
    m === nothing && return nothing
    doi = strip(m.match)
    doi = replace(doi, r"[\]\).,;]+$" => "")
    return isempty(doi) ? nothing : lowercase(doi)
end

function get_entry_doi(entry::EzXML.Node)::Union{String,Nothing}
    for tag in ["prism:doi", "doi", "dc:identifier", "identifier"]
        doi = normalize_doi(xml_child_text(entry, tag))
        doi !== nothing && return doi
    end
    return normalize_doi(get_entry_link(entry))
end

"""Get tags/categories from an entry."""
function get_entry_tags(entry::EzXML.Node)
    tags = String[]
    for child in eachelement(entry)
        cname = EzXML.nodename(child)
        if cname == "category"
            term = getattr_xml(child, "term", "")
            label = getattr_xml(child, "label", "")
            !isempty(term) && push!(tags, lowercase(term))
            !isempty(label) && push!(tags, lowercase(label))
            t = strip(nodecontent(child))
            !isempty(t) && push!(tags, lowercase(t))
        end
    end
    return tags
end

"""Get authors from an RSS/Atom entry."""
function get_entry_authors(entry::EzXML.Node)
    authors = String[]
    for child in eachelement(entry)
        cname = EzXML.nodename(child)
        if cname == "author"
            # Atom: <author><name>...</name></author>
            name_text = xml_child_text(child, "name")
            if !isempty(name_text)
                cleaned = clean_author_name(name_text)
                !isempty(cleaned) && push!(authors, cleaned)
            else
                t = strip(nodecontent(child))
                cleaned = clean_author_name(t)
                !isempty(cleaned) && push!(authors, cleaned)
            end
        elseif endswith(cname, "creator")  # dc:creator
            t = strip(nodecontent(child))
            cleaned = clean_author_name(t)
            !isempty(cleaned) && push!(authors, cleaned)
        end
    end

    # Preserve order while removing duplicates.
    deduped = String[]
    seen = Set{String}()
    for a in authors
        key = lowercase(a)
        if !(key in seen)
            push!(seen, key)
            push!(deduped, a)
        end
    end
    return deduped
end

struct FeedResponseError <: Exception
    message::String
    permanent::Bool
end

Base.showerror(io::IO, err::FeedResponseError) = print(io, err.message)

function parse_rss_response(resp::HTTP.Response, source_name::AbstractString)
    content_type = HTTP.header(resp, "Content-Type", "")
    resp.status == 200 || throw(FeedResponseError(
        "$source_name returned HTTP $(resp.status) (Content-Type: $(isempty(content_type) ? "unknown" : content_type))",
        resp.status in (401, 403, 404, 410),
    ))

    body = String(resp.body)
    if occursin(r"(?is)^\s*(?:<!doctype\s+html|<html\b)", body)
        challenge = occursin(r"(?is)<title>\s*Client Challenge\s*</title>", body) ||
                    occursin("_fs_ch_", body)
        reason = challenge ? "an anti-bot client challenge" : "an HTML page"
        throw(FeedResponseError(
            "$source_name returned HTTP 200 but served $reason instead of RSS/Atom (Content-Type: $(isempty(content_type) ? "unknown" : content_type))",
            true,
        ))
    end

    xmldoc = try
        EzXML.parsexml(body)
    catch
        # Some feeds are not valid XML — try cleaning unescaped ampersands.
        body_clean = replace(body, r"&(?!amp;|lt;|gt;|quot;|apos;|#)" => "&amp;")
        try
            EzXML.parsexml(body_clean)
        catch e
            throw(FeedResponseError("Failed to parse $source_name feed XML: $(sprint(showerror, e))", false))
        end
    end

    root_name = lowercase(last(split(EzXML.nodename(EzXML.root(xmldoc)), ':')))
    root_name in ("rss", "feed", "rdf") || throw(FeedResponseError(
        "$source_name returned XML with unexpected root element '$root_name'",
        false,
    ))
    entries = extract_feed_entries(xmldoc)
    isempty(entries) && throw(FeedResponseError(
        "$source_name returned a syntactically valid feed with no entries",
        false,
    ))
    return xmldoc, entries
end

function fetch_rss(url::AbstractString, source_name::AbstractString, group_type::Symbol;
                   section_filter::Union{AbstractString,Nothing}=nothing,
                   http_get=HTTP.get, sleep_fn=sleep)
    println("Fetching $source_name...")
    papers = Paper[]

    try
        # Cookie jar needed for Nature.com's idp.nature.com cookie gate (303→302→302 redirect chain)
        jar = HTTP.Cookies.CookieJar()
        xmldoc = nothing
        entries = EzXML.Node[]
        for attempt in 1:RSS_MAX_RETRIES
            try
                candidate = http_get(url; headers=RSS_HEADERS, readtimeout=30, status_exception=false, redirect=true, cookies=jar)
                xmldoc, entries = parse_rss_response(candidate, source_name)
                break
            catch e
                if (e isa FeedResponseError && e.permanent) || attempt == RSS_MAX_RETRIES
                    rethrow()
                end
                println("  $source_name request/feed validation failed ($(sprint(showerror, e))); retrying ($attempt/$RSS_MAX_RETRIES)...")
            end
            sleep_fn(2 * attempt)
        end
        xmldoc === nothing && error("$source_name did not return a usable RSS/Atom document")

        for entry in entries
            # Date
            published = parse_feed_date(entry)
            published === nothing && continue
            published < OLDEST_DATE && continue

            # Authors
            authors = get_entry_authors(entry)

            title = xml_child_text(entry, "title")
            isempty(title) && continue

            # Research article check
            summary_raw = xml_child_text(entry, "summary")
            isempty(summary_raw) && (summary_raw = xml_child_text(entry, "dc:description"))
            isempty(summary_raw) && (summary_raw = xml_child_text(entry, "description"))
            isempty(summary_raw) && (summary_raw = xml_child_text(entry, "content"))
            isempty(summary_raw) && (summary_raw = xml_child_text(entry, "content:encoded"))
            isempty(summary_raw) && (summary_raw = xml_child_text(entry, "encoded"))

            article_type_raw = xml_child_text(entry, "prism:section")
            !is_research_article(title, summary_raw; article_type=article_type_raw) && continue

            # Section filter
            if group_type == :section_filter && section_filter !== nothing
                tags = get_entry_tags(entry)
                sf = lowercase(section_filter)
                category_match = any(t -> occursin(sf, t), tags)
                text_match = occursin(sf, lowercase(title)) || occursin(sf, lowercase(summary_raw))
                !(category_match || text_match) && continue
            end

            # Green filter
            if group_type == :green_filter
                authors_str_check = join(authors, " ")
                !matches_green_filter(authors_str_check, title, summary_raw) && continue
            end

            # Build paper
            abstract_text = replace(summary_raw, "\n" => " ")
            images = String[]
            link = get_entry_link(entry)
            doi = get_entry_doi(entry)

            # APS cleaning
            if source_name in APS_SOURCES
                abstract_text, images = clean_aps_abstract(abstract_text)
            end

            # RSC cleaning
            if source_name in RSC_SOURCES
                rsc_abstract, rsc_authors, rsc_images = clean_rsc_abstract(summary_raw)
                !isempty(rsc_abstract) && (abstract_text = rsc_abstract)
                !isempty(rsc_authors) && (authors = [rsc_authors])
                images = rsc_images
            end

            if source_name in OPTICA_SOURCES
                optica_abstract = clean_optica_abstract(summary_raw)
                !isempty(optica_abstract) && (abstract_text = optica_abstract)
            end

            # Generic cleanup for HTML summaries such as Nature's content:encoded RSS field.
            if occursin(r"<[A-Za-z/][^>]*>", abstract_text)
                abstract_text = html_to_text(replace(abstract_text, r"</p>\s*" => "</p> "))
            end
            abstract_text = strip(replace(abstract_text, r"\s+" => " "))
            abstract_text = replace(
                abstract_text,
                r"^Nature [^,]+,\s*Published online:\s*[^;]+;\s*doi:10\.\d{4,9}/[-._;()/:A-Za-z0-9]+\s*" => ""
            )

            # Data quality checks & fallback scraping
            needs_scrape = false
            if source_name == "PNAS"
                needs_scrape = true
            elseif isempty(authors)
                needs_scrape = true
            end
            if isempty(abstract_text) || length(abstract_text) < 20
                needs_scrape = true
            end

            if needs_scrape && !isempty(link)
                println("    - Scraping metadata for: $(first(title, 30))...")
                scraped_authors, scraped_abstract, scraped_type, scraped_doi = scrape_metadata(link)

                scraped_authors !== nothing && (authors = scraped_authors)
                scraped_abstract !== nothing && (abstract_text = scraped_abstract)
                doi === nothing && scraped_doi !== nothing && (doi = scraped_doi)

                if scraped_type !== nothing && !is_research_article(title; article_type=string(scraped_type))
                    continue
                end

                # CrossRef fallback for PNAS
                if source_name == "PNAS" && (scraped_authors === nothing || scraped_abstract === nothing)
                    # Try to extract DOI from link
                    doi_match = match(r"10\.\d{4,}/[^\s?&#]+", link)
                    if doi_match !== nothing
                        doi = doi_match.match
                        println("    - CrossRef fallback for: $(first(title, 30))...")
                        cr_authors, cr_abstract = fetch_crossref_metadata(doi)
                        scraped_authors === nothing && cr_authors !== nothing && (authors = cr_authors)
                        scraped_abstract === nothing && cr_abstract !== nothing && (abstract_text = cr_abstract)
                    end
                end
            end

            # Final metadata quality gate.
            has_authors = !isempty(strip(join(authors, ", ")))
            has_abstract = length(strip(abstract_text)) >= MIN_ABSTRACT_CHARS
            if isempty(strip(title)) || isempty(strip(link)) || !has_authors || !has_abstract
                short_title = isempty(title) ? "(untitled)" : title[1:min(end, 60)]
                reason = !has_authors ? "no authors" : !has_abstract ? "no abstract" : "missing title/link"
                println("    - Skipping ($reason): $short_title")
                continue
            end

            push!(papers, Paper(
                source=source_name,
                title=replace(title, "\n" => " "),
                authors=join(authors, ", "),
                link=link,
                abstract_text=abstract_text,
                images=images,
                date=published,
                doi=doi,
            ))
        end
    catch e
        rethrow()
    end

    println("  Found $(length(papers)) papers.")
    return papers
end

# ─── Europe PMC journal fallback ─────────────────────────────────────────────

function parse_europepmc_date(item)
    for key in [:firstPublicationDate, :electronicPublicationDate]
        raw = strip(string(get(item, key, "")))
        isempty(raw) && continue
        try
            return ZonedDateTime(DateTime(Date(first(raw, min(10, length(raw))), dateformat"y-m-d")), tz"UTC")
        catch
        end
    end

    journal_info = get(item, :journalInfo, nothing)
    if journal_info !== nothing
        raw = strip(string(get(journal_info, :printPublicationDate, "")))
        if !isempty(raw)
            try
                return ZonedDateTime(DateTime(Date(first(raw, min(10, length(raw))), dateformat"y-m-d")), tz"UTC")
            catch
            end
        end
    end
    return nothing
end

function europepmc_authors(item)::String
    author_string = strip(string(get(item, :authorString, "")))
    !isempty(author_string) && return author_string

    author_block = get(item, :authorList, nothing)
    author_block === nothing && return ""
    raw_authors = get(author_block, :author, [])
    names = String[]
    for author in raw_authors
        name = strip(string(get(author, :fullName, "")))
        !isempty(name) && push!(names, name)
    end
    return join(names, ", ")
end

function europepmc_publication_types(item)::String
    type_block = get(item, :pubTypeList, nothing)
    type_block === nothing && return ""
    raw_types = get(type_block, :pubType, [])
    types = raw_types isa AbstractVector ? String[string(t) for t in raw_types] : String[string(raw_types)]
    return join(types, ", ")
end

function clean_europepmc_text(value)::String
    cleaned = strip(string(value))
    isempty(cleaned) && return ""
    occursin(r"<[A-Za-z/][^>]*>", cleaned) && (cleaned = html_to_text(cleaned))
    return strip(replace(cleaned, r"\s+" => " "))
end

function europepmc_item_to_paper(item, source_name::AbstractString, group_type::Symbol;
                                 section_filter::Union{AbstractString,Nothing}=nothing,
                                 oldest_date::ZonedDateTime=OLDEST_DATE,
                                 window_end_date::Date=WINDOW_END_DATE,
                                 metadata_lookup::Union{Nothing,Function}=nothing)
    published = parse_europepmc_date(item)
    published === nothing && error("Europe PMC record for $source_name has no usable publication date")
    published_date = publication_date_utc(published)
    published_date < publication_date_utc(oldest_date) && return nothing
    published_date > window_end_date && return nothing

    title = clean_europepmc_text(get(item, :title, ""))
    abstract_text = clean_europepmc_text(get(item, :abstractText, ""))
    article_type = europepmc_publication_types(item)
    !is_research_article(title, abstract_text; article_type=article_type, subtype=string(get(item, :subtype, ""))) && return nothing

    authors = europepmc_authors(item)
    doi = lowercase(strip(string(get(item, :doi, ""))))
    record_id = strip(string(get(item, :id, "")))
    record_source = strip(string(get(item, :source, "MED")))
    link = !isempty(doi) ? "https://doi.org/$doi" :
           (!isempty(record_id) ? "https://europepmc.org/article/$record_source/$record_id" : "")

    # Reject out-of-scope records before requiring expensive or occasionally
    # unavailable metadata. An irrelevant review with no abstract must not
    # poison an otherwise complete journal response.
    if group_type == :section_filter && section_filter !== nothing
        sf = lowercase(section_filter)
        text_match = occursin(sf, lowercase(title)) || occursin(sf, lowercase(abstract_text))
        !text_match && return nothing
    elseif group_type == :green_filter
        !matches_green_filter(authors, title, abstract_text) && return nothing
    end

    if metadata_lookup !== nothing && !isempty(doi) &&
       (isempty(strip(authors)) || length(abstract_text) < MIN_ABSTRACT_CHARS)
        lookup_authors, lookup_abstract = metadata_lookup(doi)
        if isempty(strip(authors)) && lookup_authors !== nothing
            authors = lookup_authors isa AbstractVector ? join(string.(lookup_authors), ", ") : string(lookup_authors)
        end
        if length(abstract_text) < MIN_ABSTRACT_CHARS && lookup_abstract !== nothing
            abstract_text = clean_europepmc_text(lookup_abstract)
        end
    end

    missing = String[]
    isempty(title) && push!(missing, "title")
    isempty(strip(authors)) && push!(missing, "authors")
    isempty(link) && push!(missing, "link")
    length(abstract_text) < MIN_ABSTRACT_CHARS && push!(missing, "abstract")
    if !isempty(missing)
        label = isempty(title) ? record_id : first(title, min(80, length(title)))
        error("Europe PMC research record for $source_name is missing $(join(missing, ", ")): $label")
    end

    return Paper(
        source=source_name,
        title=title,
        authors=authors,
        link=link,
        abstract_text=abstract_text,
        images=String[],
        date=published,
        doi=isempty(doi) ? nothing : doi,
    )
end

function europepmc_record_label(item)::String
    title = clean_europepmc_text(get(item, :title, ""))
    !isempty(title) && return first(title, min(100, length(title)))
    doi = strip(string(get(item, :doi, "")))
    !isempty(doi) && return doi
    return strip(string(get(item, :id, "unknown record")))
end

function screen_europepmc_items(items, source_name::AbstractString, group_type::Symbol;
                                section_filter::Union{AbstractString,Nothing}=nothing,
                                metadata_lookup::Union{Nothing,Function}=nothing,
                                warning_sink::Union{Nothing,Vector{String}}=nothing,
                                oldest_date::ZonedDateTime=OLDEST_DATE,
                                window_end_date::Date=WINDOW_END_DATE)
    papers = Paper[]
    for item in items
        try
            paper = europepmc_item_to_paper(
                item, source_name, group_type;
                section_filter=section_filter,
                metadata_lookup=metadata_lookup,
                oldest_date=oldest_date,
                window_end_date=window_end_date,
            )
            paper !== nothing && push!(papers, paper)
        catch e
            warning = "Journal source '$source_name' could not use in-window record '$(europepmc_record_label(item))': $(sprint(showerror, e))"
            warning_sink !== nothing && push!(warning_sink, warning)
            println("  ⚠ $warning")
        end
    end
    return papers
end

function europepmc_response_items(data, source_name::AbstractString; allow_empty::Bool=false)
    hit_count = Int(get(data, :hitCount, 0))
    result_list = get(data, :resultList, nothing)
    result_list === nothing && error("Europe PMC response for $source_name has no result list")
    items = get(result_list, :result, [])

    if hit_count == 0
        allow_empty || error("Europe PMC returned 0 records for $source_name; completeness cannot be confirmed")
        isempty(items) || error("Europe PMC reported 0 records but returned $(length(items)) items for $source_name")
        return hit_count, items
    end

    hit_count > length(items) && error("Europe PMC returned only $(length(items)) of $hit_count records for $source_name")
    return hit_count, items
end

function fetch_europepmc_issn_papers(issn::AbstractString, source_name::AbstractString,
                                     group_type::Symbol;
                                     section_filter::Union{AbstractString,Nothing}=nothing,
                                     warning_sink::Union{Nothing,Vector{String}}=FETCH_WARNINGS,
                                     allow_empty::Bool=false,
                                     http_get=HTTP.get, sleep_fn=sleep)
    from_date = Dates.format(DateTime(OLDEST_DATE, UTC), "yyyy-mm-dd")
    to_date = Dates.format(WINDOW_END_DATE, "yyyy-mm-dd")
    query = "ISSN:$issn AND FIRST_PDATE:[$from_date TO $to_date]"
    full_url = "$EUROPEPMC_API_URL?query=$(HTTP.escapeuri(query))&format=json&pageSize=1000&resultType=core"
    headers = ["User-Agent" => "LemmaJournalClubWeeklyUpdate/1.0 ($CROSSREF_MAILTO)"]

    data = nothing
    for attempt in 1:EUROPEPMC_MAX_RETRIES
        try
            resp = http_get(full_url; headers=headers, readtimeout=30, status_exception=false)
            if resp.status == 200
                data = JSON3.read(String(resp.body))
                break
            end
            attempt == EUROPEPMC_MAX_RETRIES && error("Europe PMC returned HTTP $(resp.status)")
            println("  $source_name Europe PMC backup returned HTTP $(resp.status); retrying ($attempt/$EUROPEPMC_MAX_RETRIES)...")
        catch e
            attempt == EUROPEPMC_MAX_RETRIES && rethrow(e)
            println("  $source_name Europe PMC backup request failed; retrying ($attempt/$EUROPEPMC_MAX_RETRIES)...")
        end
        sleep_fn(2 * attempt)
    end
    data === nothing && error("Europe PMC did not return a usable response for $source_name")

    hit_count, items = europepmc_response_items(data, source_name; allow_empty=allow_empty)
    if hit_count == 0
        println("  ✓ Europe PMC independently confirmed 0 $source_name records in the publication window.")
        return Paper[]
    end

    papers = screen_europepmc_items(
        items, source_name, group_type;
        section_filter=section_filter,
        metadata_lookup=fetch_crossref_metadata,
        warning_sink=warning_sink,
    )
    println("  ✓ Europe PMC backup screened $hit_count $source_name records and retained $(length(papers)) papers.")
    return papers
end

# ─── arXiv Fetching (direct API) ────────────────────────────────────────────

function arxiv_retry_wait_seconds(resp::HTTP.Response, attempt::Int)::Int
    retry_after_str = HTTP.header(resp, "Retry-After", "")
    if !isempty(retry_after_str)
        parsed = tryparse(Int, strip(retry_after_str))
        if parsed !== nothing && parsed > 0
            return min(parsed, ARXIV_MAX_BACKOFF_SECS)
        end
    end
    return min(3 * (2 ^ (attempt - 1)), ARXIV_MAX_BACKOFF_SECS)
end

function arxiv_enforce_rate_limit!(last_request_time::Base.RefValue{Float64})
    now_ts = time()
    elapsed = now_ts - last_request_time[]
    if elapsed < ARXIV_MIN_REQUEST_INTERVAL_SECS
        sleep(ARXIV_MIN_REQUEST_INTERVAL_SECS - elapsed)
    end
    last_request_time[] = time()
end

function arxiv_paper_id_from_link(link::AbstractString)::String
    isempty(link) && return ""
    m = match(r"arxiv\.org\/abs\/([^?#]+)", link)
    m !== nothing && return replace(m.captures[1], r"v\d+$" => "")
    tail = split(link, "/")[end]
    return replace(tail, r"v\d+$" => "")
end

function fetch_arxiv_papers_scrape(seen_ids::Set{String}=Set{String}())
    println("  Falling back to arXiv HTML scraping...")
    papers = Paper[]

    for cat in ARXIV_CATEGORIES
        listing_url = "https://arxiv.org/list/$cat/recent"
        println("  Fetching listing: $listing_url")
        listing_resp = try
            HTTP.get(listing_url; headers=["User-Agent" => ARXIV_USER_AGENT], readtimeout=30, status_exception=false)
        catch e
            println("  arXiv listing fetch error for $cat: $e")
            continue
        end
        if listing_resp.status != 200
            println("  arXiv listing error for $cat: HTTP $(listing_resp.status)")
            continue
        end

        html = String(listing_resp.body)

        # Parse date headers: <h3>Fri, 27 Mar 2026 (showing 4 of 4 entries )</h3>
        # Then parse entries between headers
        current_date = nothing
        # Extract all paper entries with their dates
        # Strategy: find each <h3> date header, then find arXiv IDs, titles, authors until next <h3>
        lines = split(html, "\n")
        i = 1
        while i <= length(lines)
            line = lines[i]
            # Check for date header
            dm = match(r"<h3>\w+,\s+(\d+)\s+(\w+)\s+(\d{4})\s+\(", line)
            if dm !== nothing
                day = parse(Int, dm.captures[1])
                month_str = dm.captures[2]
                year = parse(Int, dm.captures[3])
                month_map = Dict("Jan"=>1,"Feb"=>2,"Mar"=>3,"Apr"=>4,"May"=>5,"Jun"=>6,
                                 "Jul"=>7,"Aug"=>8,"Sep"=>9,"Oct"=>10,"Nov"=>11,"Dec"=>12)
                month = get(month_map, month_str, 0)
                if month > 0
                    current_date = ZonedDateTime(DateTime(year, month, day), tz"UTC")
                end
                i += 1
                continue
            end

            # Check for arXiv ID
            id_match = match(r"arXiv:(\d+\.\d+)", line)
            if id_match !== nothing && current_date !== nothing
                paper_id = id_match.captures[1]
                if current_date < OLDEST_DATE || paper_id in seen_ids
                    i += 1
                    continue
                end

                # Scan ahead for title and authors
                title = ""
                authors_str = ""
                for j in i:min(i+20, length(lines))
                    tl = lines[j]
                    tm = match(r"<span class='descriptor'>Title:</span>\s*(.*)", tl)
                    if tm !== nothing
                        # Title may continue on next line
                        title = strip(tm.captures[1])
                        if !endswith(title, "</div>")
                            for k in (j+1):min(j+5, length(lines))
                                next = strip(lines[k])
                                title *= " " * next
                                endswith(next, "</div>") && break
                            end
                        end
                        title = replace(title, r"<[^>]+>" => "")
                        title = strip(title)
                    end
                    am = match(r"<div class='list-authors'>(.*?)</div>", tl)
                    if am !== nothing
                        raw = am.captures[1]
                        # Extract author names from <a> tags, strip affiliation numbers like (1)
                        author_names = [strip(replace(m.captures[1], r"\s*\(\d[^)]*\)\s*" => ""))
                                        for m in eachmatch(r">([^<]+)</a>", raw)]
                        authors_str = join(author_names, ", ")
                    end
                end

                if !isempty(title) && !isempty(paper_id)
                    !is_research_article(title) && (i += 1; continue)
                    push!(seen_ids, paper_id)
                    push!(papers, Paper(
                        source="arXiv",
                        title=title,
                        authors=authors_str,
                        link="https://arxiv.org/abs/$paper_id",
                        abstract_text="",  # will be filled below
                        images=String[],
                        date=current_date,
                    ))
                end
            end
            i += 1
        end
    end

    println("  arXiv scraping found $(length(papers)) papers from listing pages.")

    if isempty(papers)
        return papers
    end

    # Fetch abstracts from individual abs pages
    println("  Fetching abstracts for $(length(papers)) papers...")
    for (idx, paper) in enumerate(papers)
        abs_url = paper.link
        try
            sleep(0.5)  # polite rate limiting for HTML pages
            abs_resp = HTTP.get(abs_url; headers=["User-Agent" => ARXIV_USER_AGENT], readtimeout=30, status_exception=false)
            if abs_resp.status == 200
                abs_html = String(abs_resp.body)
                # Extract abstract from <blockquote class="abstract mathjax">
                abs_m = match(r"<blockquote class=\"abstract mathjax\">\s*<span class=\"descriptor\">Abstract:</span>(.*?)</blockquote>"s, abs_html)
                if abs_m !== nothing
                    abstract_text = strip(replace(abs_m.captures[1], r"<[^>]+>" => ""))
                    abstract_text = replace(abstract_text, "\n" => " ")
                    abstract_text = replace(abstract_text, r"\s+" => " ")
                    papers[idx] = Paper(
                        source=paper.source, title=paper.title, authors=paper.authors,
                        link=paper.link, abstract_text=abstract_text,
                        images=paper.images, date=paper.date,
                    )
                end
            else
                println("  Warning: could not fetch abstract for $(paper.link): HTTP $(abs_resp.status)")
            end
        catch e
            println("  Warning: error fetching abstract for $(paper.link): $e")
        end
    end

    println("  arXiv HTML scraping found $(length(papers)) papers total.")
    return papers
end

function fetch_arxiv_papers_rss(seen_ids::Set{String}=Set{String}())
    println("  Falling back to arXiv RSS feeds...")
    papers = Paper[]

    for cat in ARXIV_CATEGORIES
        url = "https://rss.arxiv.org/rss/$cat"
        try
            resp = HTTP.get(url; headers=RSS_HEADERS, readtimeout=30, status_exception=false)
            if resp.status != 200
                println("  arXiv RSS error for $cat: HTTP $(resp.status)")
                continue
            end

            xmldoc = try
                EzXML.parsexml(String(resp.body))
            catch e
                println("  arXiv RSS parse error for $cat: $e")
                continue
            end

            entries = extract_feed_entries(xmldoc)
            for entry in entries
                published = parse_feed_date(entry)
                published === nothing && continue
                published < OLDEST_DATE && continue

                title = replace(xml_child_text(entry, "title"), "\n" => " ")
                isempty(title) && continue

                summary = xml_child_text(entry, "description")
                isempty(summary) && (summary = xml_child_text(entry, "summary"))
                summary = replace(summary, "\n" => " ")
                !is_research_article(title, summary) && continue

                link = get_entry_link(entry)
                paper_id = arxiv_paper_id_from_link(link)
                isempty(paper_id) && continue
                paper_id in seen_ids && continue
                push!(seen_ids, paper_id)

                authors = get_entry_authors(entry)
                push!(papers, Paper(
                    source="arXiv",
                    title=title,
                    authors=join(authors, ", "),
                    link=link,
                    abstract_text=summary,
                    images=String[],
                    date=published,
                ))
            end
        catch e
            println("  arXiv RSS fetch error for $cat: $e")
        end
    end

    println("  arXiv RSS fallback found $(length(papers)) papers.")
    return papers
end

function fetch_arxiv_papers()
    println("Fetching arXiv papers...")
    if ARXIV_MODE == "rss"
        papers = fetch_arxiv_papers_rss()
        println("  Found $(length(papers)) arXiv papers.")
        return papers
    elseif ARXIV_MODE != "auto"
        println("  Warning: Unknown ARXIV_MODE='$ARXIV_MODE'. Using 'auto'.")
    end

    query_string = join(["cat:$c" for c in ARXIV_CATEGORIES], " OR ")

    papers = Paper[]
    seen_ids = Set{String}()
    start = 0
    page_size = something(tryparse(Int, get(ENV, "ARXIV_PAGE_SIZE", "25")), 25)
    max_results = something(tryparse(Int, get(ENV, "ARXIV_MAX_RESULTS", "200")), 200)
    max_retries = something(tryparse(Int, get(ENV, "ARXIV_MAX_RETRIES", "3")), 3)
    last_request_time = Ref(0.0)
    pages_fetched = 0
    api_failed_before_first_page = false

    while start < max_results
        params = Dict(
            "search_query" => query_string,
            "sortBy" => "submittedDate",
            "sortOrder" => "descending",
            "start" => string(start),
            "max_results" => string(page_size),
        )

        query_str = join(["$k=$(HTTP.escapeuri(v))" for (k,v) in params], "&")
        url = "https://export.arxiv.org/api/query?$query_str"

        # Retry with backoff
        data = nothing
        for attempt in 1:max_retries
            try
                arxiv_enforce_rate_limit!(last_request_time)
                req_t0 = time()
                resp = HTTP.get(
                    url;
                    headers=["User-Agent" => ARXIV_USER_AGENT],
                    readtimeout=API_READ_TIMEOUT_SECS,
                    status_exception=false
                )
                if ARXIV_DEBUG
                    elapsed = round(time() - req_t0; digits=3)
                    retry_after = HTTP.header(resp, "Retry-After", "")
                    println("  [arXiv debug] start=$start attempt=$attempt status=$(resp.status) elapsed=$(elapsed)s retry_after='$(retry_after)'")
                end
                if resp.status == 429 || resp.status == 502 || resp.status == 503 || resp.status == 504
                    wait_secs = arxiv_retry_wait_seconds(resp, attempt)
                    if attempt < max_retries
                        println("  arXiv temporary error ($(resp.status)). Waiting $(wait_secs)s (attempt $attempt/$max_retries)...")
                        sleep(wait_secs)
                        continue
                    else
                        println("  ❌ arXiv temporary errors persisted after $max_retries attempts.")
                        api_failed_before_first_page = (pages_fetched == 0)
                        break
                    end
                elseif resp.status >= 500
                    wait_secs = min(10 * attempt, 60)
                    if attempt < max_retries
                        println("  arXiv server error ($(resp.status)). Waiting $(wait_secs)s (attempt $attempt/$max_retries)...")
                        sleep(wait_secs)
                        continue
                    end
                end
                resp.status >= 400 && error("HTTP $(resp.status)")
                data = String(resp.body)
                break
            catch e
                wait_secs = min(10 * (2 ^ (attempt - 1)), 120)
                if ARXIV_DEBUG
                    println("  [arXiv debug] start=$start attempt=$attempt exception=$(typeof(e))")
                end
                if attempt < max_retries
                    println("  arXiv request error: $e. Waiting $(wait_secs)s (attempt $attempt/$max_retries)...")
                    sleep(wait_secs)
                else
                    println("  ❌ arXiv failed after $max_retries attempts: $e")
                    api_failed_before_first_page = (pages_fetched == 0)
                    break
                end
            end
        end

        data === nothing && break

        xmldoc = try
            EzXML.parsexml(data)
        catch e
            println("  Warning: Could not parse arXiv XML: $e")
            api_failed_before_first_page = (pages_fetched == 0)
            break
        end

        root_el = EzXML.root(xmldoc)
        atom_entries = [n for n in eachelement(root_el) if EzXML.nodename(n) == "entry"]
        isempty(atom_entries) && break

        done = false
        for entry in atom_entries
            # Published date
            pub_str = xml_child_text(entry, "published")
            published = try
                m = match(r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})", pub_str)
                if m !== nothing
                    ZonedDateTime(DateTime(
                        parse(Int, m.captures[1]), parse(Int, m.captures[2]),
                        parse(Int, m.captures[3]), parse(Int, m.captures[4]),
                        parse(Int, m.captures[5]), parse(Int, m.captures[6])), tz"UTC")
                else; now(tz"UTC");
                end
            catch; now(tz"UTC");
            end

            if published < OLDEST_DATE
                done = true; break;
            end

            # ID dedup
            id_str = xml_child_text(entry, "id")
            paper_id = replace(split(split(id_str, "/")[end], "v")[1], r"\s+" => "")
            paper_id in seen_ids && continue
            push!(seen_ids, paper_id)

            title = replace(xml_child_text(entry, "title"), "\n" => " ")
            summary = replace(xml_child_text(entry, "summary"), "\n" => " ")

            !is_research_article(title, summary) && continue

            # Authors
            author_names = String[]
            for child in eachelement(entry)
                if EzXML.nodename(child) == "author"
                    name = xml_child_text(child, "name")
                    !isempty(name) && push!(author_names, name)
                end
            end

            push!(papers, Paper(
                source="arXiv",
                title=title,
                authors=join(author_names, ", "),
                link=id_str,
                abstract_text=summary,
                images=String[],
                date=published,
            ))
        end

        done && break
        pages_fetched += 1
        start += page_size
        # Additional inter-page delay to stay safely below arXiv API limits.
        sleep(1)
    end

    if api_failed_before_first_page && isempty(papers)
        papers = fetch_arxiv_papers_scrape(seen_ids)
        if isempty(papers)
            papers = fetch_arxiv_papers_rss(seen_ids)
        end
    end

    println("  Found $(length(papers)) arXiv papers.")
    return papers
end

# ─── bioRxiv Fetching ────────────────────────────────────────────────────────

function biorxiv_retry_wait_seconds(attempt::Int)::Int
    return min(3 * (2 ^ (attempt - 1)), BIORXIV_MAX_BACKOFF_SECS)
end

function biorxiv_doi_from_link(link::AbstractString)::Union{String,Nothing}
    m = match(r"10\.\d{4,9}/[-._;()/:A-Za-z0-9]+", link)
    return m === nothing ? nothing : m.match
end

"""Return a bioRxiv preprint's first-posted date when it is encoded in its DOI."""
function biorxiv_original_date(doi::AbstractString, reported_date::ZonedDateTime)::ZonedDateTime
    # Both current bioRxiv DOI prefixes retain the original YYYY.MM.DD in the
    # suffix. The API's `date` is the latest version date, which otherwise makes
    # old revised manuscripts look like newly published papers.
    m = match(r"/(20\d{2})\.(\d{2})\.(\d{2})(?:\.|$)", lowercase(doi))
    m === nothing && return reported_date
    try
        original = ZonedDateTime(
            DateTime(parse(Int, m.captures[1]), parse(Int, m.captures[2]), parse(Int, m.captures[3])),
            tz"UTC",
        )
        return min(original, reported_date)
    catch
        return reported_date
    end
end

function biorxiv_api_url(start_date::AbstractString, end_date::AbstractString, cursor::Integer)::String
    category = HTTP.escapeuri(BIORXIV_COLLECTION)
    return "https://api.biorxiv.org/details/biorxiv/$start_date/$end_date/$cursor/json?category=$category"
end

function deduplicate_biorxiv_papers(papers::Vector{Paper})::Vector{Paper}
    unique_papers = Dict{String, Paper}()
    for p in papers
        key = lowercase(something(p.doi, strip(p.title)))
        if !haskey(unique_papers, key) || p.date < unique_papers[key].date
            unique_papers[key] = p
        end
    end

    final = collect(values(unique_papers))
    sort!(final; by=p -> p.date, rev=true)
    return final
end

function fetch_biorxiv_papers_rss()
    println("  Falling back to bioRxiv RSS feeds...")

    urls = [
        "https://connect.biorxiv.org/biorxiv_xml.php?subject=$(HTTP.escapeuri(BIORXIV_COLLECTION))",
        "https://www.biorxiv.org/rss/recent.xml",
    ]

    rss_papers = Paper[]
    for (i, url) in enumerate(urls)
        feed_papers = try
            if i == 1
                fetch_rss(url, "bioRxiv", :include_all)
            else
                fetch_rss(url, "bioRxiv", :section_filter; section_filter=BIORXIV_COLLECTION)
            end
        catch e
            println("  bioRxiv RSS backup feed failed: $e")
            Paper[]
        end
        append!(rss_papers, feed_papers)
        !isempty(feed_papers) && break
    end

    papers = Paper[]
    for p in rss_papers
        doi = biorxiv_doi_from_link(p.link)
        original_date = doi === nothing ? p.date : biorxiv_original_date(doi, p.date)
        publication_is_in_window(original_date) || continue
        push!(papers, Paper(
            source="bioRxiv",
            title=p.title,
            authors=p.authors,
            link=p.link,
            abstract_text=clean_biorxiv_abstract(p.abstract),
            images=String[],
            date=original_date,
            doi=doi,
        ))
    end

    final = deduplicate_biorxiv_papers(papers)
    println("  bioRxiv RSS fallback found $(length(final)) papers.")
    return final
end

function fetch_biorxiv_papers()
    println("Fetching bioRxiv papers...")
    if BIORXIV_MODE == "rss"
        papers = fetch_biorxiv_papers_rss()
        println("  Found $(length(papers)) bioRxiv papers (biophysics).")
        return papers
    elseif BIORXIV_MODE != "auto"
        println("  Warning: Unknown BIORXIV_MODE='$BIORXIV_MODE'. Using 'auto'.")
    end

    start_date = Dates.format(DateTime(OLDEST_DATE, UTC), "yyyy-mm-dd")
    end_date = Dates.format(WINDOW_END_DATE, "yyyy-mm-dd")

    papers = Paper[]
    cursor = 0
    max_retries = something(tryparse(Int, get(ENV, "BIORXIV_MAX_RETRIES", "3")), 3)
    pages_fetched = 0
    api_complete = false
    api_problem = nothing
    t0 = time()

    while true
        if time() - t0 > BIORXIV_MAX_TOTAL_SECS
            api_problem = "bioRxiv API pagination exceeded its $(BIORXIV_MAX_TOTAL_SECS)-second budget"
            println("  bioRxiv primary API stopped: $api_problem. Trying the RSS backup.")
            break
        end
        if pages_fetched >= BIORXIV_MAX_PAGES
            api_problem = "bioRxiv API pagination exceeded its $(BIORXIV_MAX_PAGES)-page budget"
            println("  bioRxiv primary API stopped: $api_problem. Trying the RSS backup.")
            break
        end

        url = biorxiv_api_url(start_date, end_date, cursor)

        data = nothing
        for attempt in 1:max_retries
            try
                req_t0 = time()
                resp = HTTP.get(url; connect_timeout=BIORXIV_CONNECT_TIMEOUT_SECS, readtimeout=API_READ_TIMEOUT_SECS, status_exception=false)
                if BIORXIV_DEBUG
                    elapsed = round(time() - req_t0; digits=3)
                    println("  [bioRxiv debug] cursor=$cursor attempt=$attempt status=$(resp.status) elapsed=$(elapsed)s")
                end
                if resp.status == 429 || resp.status == 502 || resp.status == 503 || resp.status == 504
                    wait_secs = biorxiv_retry_wait_seconds(attempt)
                    if attempt < max_retries
                        println("  bioRxiv temporary error ($(resp.status)) at cursor $cursor. Waiting $(wait_secs)s (attempt $attempt/$max_retries)...")
                        sleep(wait_secs)
                        continue
                    else
                        println("  ❌ bioRxiv temporary errors persisted after $max_retries attempts.")
                        api_problem = "bioRxiv API returned HTTP $(resp.status) after $max_retries attempts at cursor $cursor"
                        break
                    end
                end
                resp.status >= 400 && error("HTTP $(resp.status)")
                data = JSON3.read(String(resp.body))
                break
            catch e
                wait_secs = biorxiv_retry_wait_seconds(attempt)
                if attempt < max_retries
                    println("  bioRxiv error at cursor $cursor: $e. Waiting $(wait_secs)s (attempt $attempt/$max_retries)...")
                    sleep(wait_secs)
                else
                    println("  ❌ bioRxiv failed after $max_retries attempts at cursor $cursor: $e")
                    api_problem = "bioRxiv API failed after $max_retries attempts at cursor $cursor"
                end
            end
        end

        if data === nothing || !haskey(data, :collection)
            api_problem === nothing && (api_problem = "bioRxiv API returned no paper collection at cursor $cursor")
            break
        end

        for item in data.collection
            cat = get(item, :category, "")
            lowercase(cat) != lowercase(BIORXIV_COLLECTION) && continue

            reported_date = try
                ZonedDateTime(DateTime(string(item.date), "yyyy-mm-dd"), tz"UTC")
            catch
                now(tz"UTC")
            end

            authors = string(get(item, :authors, ""))
            raw_abstract = replace(string(item.abstract), "\n" => " ")
            clean_abs = clean_biorxiv_abstract(raw_abstract)
            doi = string(item.doi)
            version = string(item.version)
            paper_date = biorxiv_original_date(doi, reported_date)
            publication_is_in_window(paper_date) || continue

            push!(papers, Paper(
                source="bioRxiv",
                title=replace(string(item.title), "\n" => " "),
                authors=authors,
                link="https://www.biorxiv.org/content/$(doi)v$(version)",
                abstract_text=clean_abs,
                images=String[],
                date=paper_date,
                doi=doi,
            ))
        end

        messages = get(data, :messages, [Dict()])
        msg = isempty(messages) ? Dict() : first(messages)
        count = parse(Int, string(get(msg, :count, "0")))
        total = parse(Int, string(get(msg, :total, "0")))
        msg_cursor = parse(Int, string(get(msg, :cursor, string(cursor))))
        new_cursor = cursor + count
        if BIORXIV_DEBUG
            println("  [bioRxiv debug] msg_cursor=$msg_cursor count=$count total=$total next_cursor=$new_cursor")
        end

        pages_fetched += 1
        if new_cursor >= total || count == 0
            api_complete = true
            break
        end
        if new_cursor <= cursor
            api_problem = "bioRxiv API cursor did not advance (cursor=$cursor, next=$new_cursor)"
            println("  bioRxiv primary API stopped: $api_problem. Trying the RSS backup.")
            break
        end
        cursor = new_cursor
        sleep(0.5)
    end

    final = deduplicate_biorxiv_papers(papers)
    if !api_complete || isempty(final)
        backup = try
            fetch_biorxiv_papers_rss()
        catch e
            println("  bioRxiv RSS backup failed: $e")
            Paper[]
        end

        if !isempty(backup)
            final = deduplicate_biorxiv_papers(vcat(final, backup))
            if !api_complete
                println("  ✓ bioRxiv RSS backup recovered the incomplete API scrape; no manual intervention is needed.")
            end
        elseif !api_complete
            reason = something(api_problem, "bioRxiv API did not complete")
            warning = "$reason, and the RSS backup returned 0 papers; the bioRxiv portion of this edition may be incomplete."
            push!(FETCH_WARNINGS, warning)
            println("  ⚠ $warning")
        end
    end

    println("  Found $(length(final)) bioRxiv papers (biophysics).")
    return final
end

# ─── CrossRef ORCID Fetching ────────────────────────────────────────────────

function _query_crossref_orcid(orcid::String, author_name::String, from_date::String;
                               http_get=HTTP.get, sleep_fn=sleep, scrape=scrape_metadata)
    papers = Paper[]
    max_retries = 4
    url = "https://api.crossref.org/works"
    params = Dict(
        "filter" => "orcid:$orcid,from-pub-date:$from_date,until-pub-date:$WINDOW_END_DATE",
        "rows" => "1000",
        "sort" => "published",
        "order" => "desc",
        "mailto" => CROSSREF_MAILTO,
    )

    query_str = join(["$k=$(HTTP.escapeuri(v))" for (k,v) in params], "&")
    full_url = "$url?$query_str"

    for attempt in 1:max_retries
        try
            resp = http_get(full_url; connect_timeout=10, readtimeout=15,
                            status_exception=false, retry=false)
            if resp.status == 200
                data = JSON3.read(String(resp.body))
                message = get(data, :message, Dict())
                items = get(message, :items, [])
                total = get(message, Symbol("total-results"), length(items))
                total > length(items) && error("Incomplete Crossref author response for $author_name: $(length(items)) of $total records")
                for item in items
                    crossref_research_record(item) || continue
                    title_parts = get(item, :title, ["No Title"])
                    title = isempty(title_parts) ? "No Title" : string(first(title_parts))
                    title = strip(html_to_text(replace(title, "\n" => " ")))
                    is_research_article(title) || continue

                    # Authors
                    authors_raw = get(item, :author, [])
                    authors_list = String[]
                    for a in authors_raw
                        given = string(get(a, :given, ""))
                        family = string(get(a, :family, ""))
                        if !isempty(given) && !isempty(family)
                            push!(authors_list, "$given $family")
                        elseif !isempty(family)
                            push!(authors_list, family)
                        end
                    end
                    authors_str = isempty(authors_list) ? "Unknown" : join(authors_list, ", ")

                    # DOI + link
                    doi = something(normalize_doi(string(get(item, :DOI, ""))), "")
                    link = !isempty(doi) ? "https://doi.org/$doi" : string(get(item, :URL, ""))

                    # Abstract
                    abstract_text = string(get(item, :abstract, ""))
                    if !isempty(abstract_text)
                        abstract_text = replace(abstract_text, r"<[^>]+>" => "")
                        abstract_text = strip(abstract_text)
                    end

                    # Effective date: earliest non-future date (online/posted/created/etc.)
                    pub_date = crossref_effective_date(item)
                    pub_date === nothing && continue
                    publication_is_in_window(pub_date) || continue
                    if isempty(abstract_text) && !isempty(doi)
                        # Crossref may deposit only the DOI and byline. Use the publisher's
                        # article URL and check its DOI before accepting the page abstract.
                        primary = get(get(item, :resource, (;)), :primary, (;))
                        article_url = string(get(primary, :URL, link))
                        if startswith(article_url, "https://")
                            _, recovered, _, page_doi = scrape(article_url; abstract_only=true)
                            if page_doi == doi && recovered !== nothing && length(recovered) >= MIN_ABSTRACT_CHARS
                                abstract_text = recovered
                            end
                        end
                    end

                    push!(papers, Paper(
                        source="CrossRef/Featured",
                        title=title,
                        authors=authors_str,
                        link=link,
                        abstract_text=abstract_text,
                        images=String[],
                        date=pub_date,
                        doi=!isempty(doi) ? doi : nothing,
                    ))
                end
                return papers
            elseif resp.status in (408, 429) || 500 <= resp.status <= 599
                retry_after = tryparse(Int, strip(HTTP.header(resp, "Retry-After", "")))
                wait_secs = retry_after === nothing ? 5 * attempt : clamp(retry_after, 1, 60)
                if attempt < max_retries
                    println("  ⚠ CrossRef HTTP $(resp.status) for $author_name. Waiting $(wait_secs)s (attempt $attempt/$max_retries)...")
                    sleep_fn(wait_secs)
                    continue
                else
                    error("CrossRef failed for $author_name: HTTP $(resp.status) after $max_retries attempts")
                end
            else
                error("CrossRef failed for $author_name: HTTP $(resp.status)")
            end
        catch e
            e isa InterruptException && rethrow()
            e isa ErrorException && rethrow()
            transient = e isa HTTP.TimeoutError || e isa HTTP.ConnectError ||
                        e isa HTTP.RequestError || e isa EOFError || e isa Base.IOError
            if transient && attempt < max_retries
                println("  ⚠ CrossRef connection failed for $author_name; retrying (attempt $attempt/$max_retries)...")
                sleep_fn(3 * attempt)
            else
                error("CrossRef failed for $author_name: $e")
            end
        end
    end
    error("CrossRef exhausted retries for $author_name")
end

function fetch_crossref_papers()
    println("Fetching CrossRef papers for Green Authors ($(length(GREEN_ORCIDS)) with ORCIDs)...")

    isempty(GREEN_ORCIDS) && (println("  No Green Authors with ORCIDs found to search."); return Paper[])

    from_date = Dates.format(DateTime(OLDEST_DATE, UTC), "yyyy-mm-dd")

    # Sequential fetch to avoid rate-limiting
    results = Vector{Vector{Paper}}(undef, length(GREEN_ORCIDS))
    for (i, (orcid, name)) in enumerate(GREEN_ORCIDS)
        results[i] = _query_crossref_orcid(orcid, name, from_date)
        i < length(GREEN_ORCIDS) && sleep(0.2)
    end

    papers = Paper[]
    for r in results
        append!(papers, r)
    end

    # Deduplicate
    unique = Dict{String, Paper}()
    for p in papers
        key = something(normalize_doi(something(p.doi, p.link)), lowercase(p.title))
        haskey(unique, key) || (unique[key] = p)
    end

    println("  Found $(length(unique)) unique papers from CrossRef.")
    return collect(values(unique))
end

# ─── CrossRef ISSN Fetching (journal source / independent fallback) ──────────

function crossref_item_to_paper(item, source_name::AbstractString, group_type::Symbol;
                                section_filter::Union{AbstractString,Nothing}=nothing)
    crossref_research_record(item) || return nothing
    pub_date = crossref_effective_date(item)
    pub_date === nothing && error("Crossref record for $source_name has no usable publication date")
    publication_is_in_window(pub_date) || return nothing

    title_parts = get(item, :title, String[])
    title = isempty(title_parts) ? "" : clean_europepmc_text(first(title_parts))
    abstract_text = clean_europepmc_text(get(item, :abstract, ""))
    article_type = string(get(item, :type, ""))
    !is_research_article(title, abstract_text; article_type=article_type, subtype=string(get(item, :subtype, ""))) && return nothing

    authors_list = String[]
    for author in get(item, :author, [])
        given = strip(string(get(author, :given, "")))
        family = strip(string(get(author, :family, "")))
        name = strip(join(filter(!isempty, [given, family]), " "))
        !isempty(name) && push!(authors_list, name)
    end
    authors = join(authors_list, ", ")
    doi = something(normalize_doi(string(get(item, :DOI, ""))), "")
    link = !isempty(doi) ? "https://doi.org/$doi" : strip(string(get(item, :URL, "")))

    if group_type == :section_filter && section_filter !== nothing
        sf = lowercase(section_filter)
        (occursin(sf, lowercase(title)) || occursin(sf, lowercase(abstract_text))) || return nothing
    elseif group_type == :green_filter
        matches_green_filter(authors, title, abstract_text) || return nothing
    end

    missing = String[]
    isempty(title) && push!(missing, "title")
    isempty(authors) && push!(missing, "authors")
    isempty(link) && push!(missing, "link")
    length(abstract_text) < MIN_ABSTRACT_CHARS && push!(missing, "abstract")
    if !isempty(missing)
        label = isempty(title) ? something(normalize_doi(doi), "unknown record") : first(title, min(100, length(title)))
        error("Crossref research record for $source_name is missing $(join(missing, ", ")): $label")
    end

    return Paper(
        source=source_name,
        title=title,
        authors=authors,
        link=link,
        abstract_text=abstract_text,
        images=String[],
        date=pub_date,
        doi=isempty(doi) ? nothing : doi,
    )
end

function fetch_crossref_issn_source(issn::AbstractString, source_name::AbstractString,
                                    group_type::Symbol;
                                    section_filter::Union{AbstractString,Nothing}=nothing,
                                    warning_sink::Union{Nothing,Vector{String}}=FETCH_WARNINGS,
                                    http_get=HTTP.get, sleep_fn=sleep)
    println("  Querying Crossref for $source_name (ISSN: $issn)...")
    from_date = Dates.format(OLDEST_PUBLICATION_DATE, "yyyy-mm-dd")
    to_date = Dates.format(WINDOW_END_DATE, "yyyy-mm-dd")
    params = Dict(
        "filter" => "issn:$issn,from-pub-date:$from_date,until-pub-date:$to_date",
        "rows" => "1000",
        "sort" => "published",
        "order" => "desc",
        "mailto" => CROSSREF_MAILTO,
    )
    query_str = join(["$key=$(HTTP.escapeuri(value))" for (key, value) in params], "&")
    full_url = "https://api.crossref.org/works?$query_str"

    data = nothing
    max_retries = 3
    for attempt in 1:max_retries
        try
            resp = http_get(full_url; readtimeout=15, status_exception=false)
            if resp.status == 200
                data = JSON3.read(String(resp.body))
                break
            end
            attempt == max_retries && error("Crossref returned HTTP $(resp.status)")
            println("  $source_name Crossref request returned HTTP $(resp.status); retrying ($attempt/$max_retries)...")
        catch e
            attempt == max_retries && rethrow()
            println("  $source_name Crossref request failed ($(sprint(showerror, e))); retrying ($attempt/$max_retries)...")
        end
        sleep_fn(3 * attempt)
    end
    data === nothing && error("Crossref did not return a usable response for $source_name")

    message = get(data, :message, nothing)
    message === nothing && error("Crossref response for $source_name has no message object")
    items = get(message, :items, [])
    total_results = Int(get(message, Symbol("total-results"), length(items)))
    total_results == 0 && error("Crossref returned 0 records for $source_name; completeness cannot be confirmed")
    total_results > length(items) && error("Crossref returned only $(length(items)) of $total_results records for $source_name")

    papers = Paper[]
    for item in items
        try
            paper = crossref_item_to_paper(item, source_name, group_type;
                                            section_filter=section_filter)
            paper !== nothing && push!(papers, paper)
        catch e
            label = begin
                titles = get(item, :title, String[])
                isempty(titles) ? string(get(item, :DOI, "unknown record")) : first(string(first(titles)), min(100, length(string(first(titles)))))
            end
            warning = "Journal source '$source_name' could not use in-window Crossref record '$label': $(sprint(showerror, e))"
            warning_sink !== nothing && push!(warning_sink, warning)
            println("  ⚠ $warning")
        end
    end
    println("  ✓ Crossref screened $total_results $source_name records and retained $(length(papers)) papers.")
    return papers
end

function fetch_crossref_issn_papers(;
        sources=CROSSREF_JOURNAL_ISSNS,
        crossref_fetcher=fetch_crossref_issn_source,
        europepmc_fetcher=fetch_europepmc_issn_papers,
        warning_sink=FETCH_WARNINGS,
        sleep_fn=sleep)
    isempty(sources) && return Paper[]
    println("Fetching papers from journals without RSS (via structured ISSN sources)...")
    papers = Paper[]
    for (issn, journal_name) in sources
        try
            append!(papers, crossref_fetcher(
                issn, journal_name, :green_filter; warning_sink=warning_sink,
            ))
        catch primary_error
            backup_issn = get(CROSSREF_JOURNAL_EUROPEPMC_BACKUP_ISSNS, journal_name, nothing)
            if backup_issn === nothing
                warning = "Journal source '$journal_name' failed through Crossref ISSN $issn: $(sprint(showerror, primary_error))"
                push!(warning_sink, warning)
                println("  ⚠ $warning")
            else
                println("  ⚠ $journal_name Crossref primary failed. Checking Europe PMC (ISSN $backup_issn)...")
                try
                    append!(papers, europepmc_fetcher(
                        backup_issn, journal_name, :green_filter;
                        warning_sink=warning_sink,
                        allow_empty=true,
                    ))
                    println("  ✓ $journal_name recovered or independently confirmed empty through Europe PMC.")
                catch backup_error
                    warning = "Journal source '$journal_name' remained unavailable after Crossref ISSN $issn and Europe PMC ISSN $backup_issn: " *
                              "Crossref primary failed ($(sprint(showerror, primary_error))); " *
                              "Europe PMC backup failed ($(sprint(showerror, backup_error)))"
                    push!(warning_sink, warning)
                    println("  ⚠ $warning")
                end
            end
        end
        sleep_fn(0.3)
    end
    println("  Found $(length(papers)) total papers from ISSN queries.")
    return papers
end

"""Try independently hosted journal sources, preserving the errors if all fail."""
function fetch_journal_feed(feed;
                            rss_fetcher=fetch_rss,
                            europepmc_fetcher=fetch_europepmc_issn_papers,
                            crossref_fetcher=fetch_crossref_issn_source,
                            warning_sink=FETCH_WARNINGS)
    structured_group = get(JOURNAL_STRUCTURED_GROUPS, feed.name, feed.group)
    routes = Pair{String,Function}[]
    primary_issn = get(JOURNAL_EUROPEPMC_PRIMARY_ISSNS, feed.name, nothing)
    if primary_issn === nothing
        push!(routes, "RSS" => warnings -> rss_fetcher(
            feed.url, feed.name, feed.group; section_filter=feed.section_filter,
        ))
    end
    europepmc_issn = something(primary_issn, get(JOURNAL_EUROPEPMC_BACKUP_ISSNS, feed.name, ""))
    if !isempty(europepmc_issn)
        push!(routes, "Europe PMC (ISSN $europepmc_issn)" => warnings -> europepmc_fetcher(
            europepmc_issn, feed.name, structured_group;
            section_filter=feed.section_filter, warning_sink=warnings,
        ))
    end
    crossref_issn = get(JOURNAL_CROSSREF_BACKUP_ISSNS, feed.name, nothing)
    if crossref_issn !== nothing
        push!(routes, "Crossref (ISSN $crossref_issn)" => warnings -> crossref_fetcher(
            crossref_issn, feed.name, structured_group;
            section_filter=feed.section_filter, warning_sink=warnings,
        ))
    end

    failures = String[]
    for (label, fetcher) in routes
        route_warnings = String[]
        try
            papers = fetcher(route_warnings)
            # Unresolved records still block publication, even if the request
            # itself succeeded. A backup must not silently erase these warnings.
            append!(warning_sink, route_warnings)
            println("  ✓ $(feed.name) fetched through $label ($(length(papers)) papers).")
            return papers
        catch e
            append!(warning_sink, route_warnings)
            push!(failures, "$label failed ($(sprint(showerror, e)))")
            println("  ⚠ $(feed.name) $(last(failures))")
        end
    end
    error(join(failures, "; "))
end

"""Cache the journal stage only after every source passes its completeness checks."""
function fetch_journal_papers!(checkpoint;
                               feeds=JOURNAL_FEEDS,
                               fetcher=fetch_journal_feed,
                               warning_sink=FETCH_WARNINGS,
                               save_fn=save_checkpoint)
    if haskey(checkpoint, "rss")
        papers = checkpoint["rss"]
        println("  ↺ RSS feeds: $(length(papers)) papers (from checkpoint)")
        return papers
    end

    results = [Paper[] for _ in feeds]
    source_warnings = [String[] for _ in feeds]
    @sync for (i, feed) in enumerate(feeds)
        @async try
            results[i] = fetcher(feed; warning_sink=source_warnings[i])
        catch e
            warning = "Journal source '$(feed.name)' remained unavailable after its configured primary and fallback paths: $(sprint(showerror, e))"
            push!(source_warnings[i], warning)
            println("  ❌ $warning")
        end
    end
    papers = Paper[]
    for (result, warnings) in zip(results, source_warnings)
        append!(papers, result)
        append!(warning_sink, warnings)
    end
    if all(isempty, source_warnings)
        checkpoint["rss"] = papers
        save_fn(checkpoint)
    else
        println("  Journal stage is incomplete; leaving it uncached so the next run retries it.")
    end
    println("  ✓ RSS feeds: $(length(papers)) papers")
    return papers
end

# ─── Checkpoint system ────────────────────────────────────────────────────────

const CHECKPOINT_FILE = "fetch_checkpoint.json"
const CHECKPOINT_VERSION = 3 # Earlier stages used the old author list and missing-abstract handling.
const FETCH_CLEAN = get(ENV, "FETCH_CLEAN", "0") == "1"

function _papers_to_dicts(papers::Vector{Paper})
    [Dict("source" => p.source, "title" => p.title, "authors" => p.authors,
          "link" => p.link, "abstract" => p.abstract, "images" => p.images,
          "date" => Dates.format(DateTime(p.date, UTC), "yyyy-mm-ddTHH:MM:SS+00:00"),
          "doi" => p.doi) for p in papers]
end

function _dicts_to_papers(items)::Vector{Paper}
    papers = Paper[]
    for item in items
        pub_date = try
            ZonedDateTime(DateTime(string(item.date)[1:19], "yyyy-mm-ddTHH:MM:SS"), tz"UTC")
        catch
            now(tz"UTC")
        end
        doi_val = get(item, :doi, nothing)
        push!(papers, Paper(
            source=string(get(item, :source, "")),
            title=string(get(item, :title, "")),
            authors=string(get(item, :authors, "")),
            link=string(get(item, :link, "")),
            abstract_text=string(get(item, :abstract, "")),
            images=String[string(x) for x in get(item, :images, [])],
            date=pub_date,
            doi=doi_val === nothing || string(doi_val) == "null" ? nothing : string(doi_val),
        ))
    end
    return papers
end

function load_checkpoint()::Dict{String, Vector{Paper}}
    FETCH_CLEAN && return Dict{String, Vector{Paper}}()
    !isfile(CHECKPOINT_FILE) && return Dict{String, Vector{Paper}}()
    try
        data = JSON3.read(read(CHECKPOINT_FILE, String))
        get(data, :version, 0) == CHECKPOINT_VERSION || return Dict{String, Vector{Paper}}()
        # Check if checkpoint is from the current date range
        cp_date = string(get(data, :from_date, ""))
        current_from = Dates.format(DateTime(OLDEST_DATE, UTC), "yyyy-mm-dd")
        if cp_date != current_from
            println("  Checkpoint is stale (from $cp_date, need $current_from). Starting fresh.")
            return Dict{String, Vector{Paper}}()
        end
        stages = get(data, :stages, Dict())
        result = Dict{String, Vector{Paper}}()
        for (k, v) in pairs(stages)
            result[string(k)] = _dicts_to_papers(v)
        end
        println("  Loaded checkpoint with stages: $(join(keys(result), ", "))")
        return result
    catch e
        println("  Warning: Could not load checkpoint: $e. Starting fresh.")
        return Dict{String, Vector{Paper}}()
    end
end

function save_checkpoint(checkpoint::Dict{String, Vector{Paper}})
    from_date = Dates.format(DateTime(OLDEST_DATE, UTC), "yyyy-mm-dd")
    stages_dict = Dict(k => _papers_to_dicts(v) for (k, v) in checkpoint)
    out = Dict("version" => CHECKPOINT_VERSION, "from_date" => from_date, "stages" => stages_dict)
    open(CHECKPOINT_FILE, "w") do f
        JSON3.pretty(f, out)
    end
end

function delete_checkpoint()
    isfile(CHECKPOINT_FILE) && rm(CHECKPOINT_FILE)
end

"""Deduplicate papers across sources using canonical DOI first, then markup-free title."""
function deduplicate_papers(papers::Vector{Paper})::Vector{Paper}
    is_featured(paper::Paper) = paper.source == "CrossRef/Featured"
    function should_replace(existing::Paper, candidate::Paper)
        is_featured(candidate) && !is_featured(existing) && return true
        is_featured(existing) && !is_featured(candidate) && return false
        return candidate.date < existing.date
    end

    unique_by_doi = Dict{String, Paper}()
    no_doi_papers = Paper[]
    for paper in papers
        isempty(nonpaper_reason(paper.title; doi=something(paper.doi, ""), link=paper.link)) || continue
        doi = paper.doi === nothing ? nothing : normalize_doi(paper.doi)
        doi === nothing && (doi = normalize_doi(paper.link))
        if doi === nothing
            push!(no_doi_papers, paper)
        else
            paper.doi = doi
            # Either source may carry the only abstract. Keep the featured tag
            # and copy text only between records for the same DOI.
            if haskey(unique_by_doi, doi)
                other = unique_by_doi[doi]
                for (featured, alternate) in ((paper, other), (other, paper))
                    if is_featured(featured) && length(featured.abstract) < MIN_ABSTRACT_CHARS &&
                       length(alternate.abstract) >= MIN_ABSTRACT_CHARS
                        featured.abstract = alternate.abstract
                    end
                end
            end
            if !haskey(unique_by_doi, doi) || should_replace(unique_by_doi[doi], paper)
                unique_by_doi[doi] = paper
            end
        end
    end

    unique_by_title = Dict{String, Paper}()
    for paper in vcat(collect(values(unique_by_doi)), no_doi_papers)
        title = normalize_title_identity(paper.title)
        if !haskey(unique_by_title, title) || should_replace(unique_by_title[title], paper)
            unique_by_title[title] = paper
        end
    end
    return collect(values(unique_by_title))
end

# ─── Main orchestrator ───────────────────────────────────────────────────────

function fetch_and_display_papers()
    empty!(FETCH_WARNINGS)
    isfile(FETCH_WARNINGS_FILE) && rm(FETCH_WARNINGS_FILE)
    println("Fetching papers from $(Dates.format(OLDEST_PUBLICATION_DATE, "yyyy-mm-dd")) through $(Dates.format(WINDOW_END_DATE, "yyyy-mm-dd"))...")
    FETCH_CLEAN && println("  FETCH_CLEAN=1: ignoring any checkpoint.")

    checkpoint = load_checkpoint()
    all_papers = Paper[]

    # 0. CrossRef (Featured) — errors propagate and halt the pipeline
    if haskey(checkpoint, "crossref")
        crossref_papers = checkpoint["crossref"]
        println("  ↺ CrossRef: $(length(crossref_papers)) papers (from checkpoint)")
    else
        crossref_papers = fetch_crossref_papers()
        println("  ✓ CrossRef: $(length(crossref_papers)) papers")
        checkpoint["crossref"] = crossref_papers
        save_checkpoint(checkpoint)
    end
    append!(all_papers, crossref_papers)

    # 1. arXiv
    if haskey(checkpoint, "arxiv")
        arxiv_papers = checkpoint["arxiv"]
        println("  ↺ arXiv: $(length(arxiv_papers)) papers (from checkpoint)")
    else
        arxiv_papers = fetch_arxiv_papers()
        if isempty(arxiv_papers)
            error("FATAL: arXiv returned 0 papers. Aborting to avoid incomplete output.")
        end
        println("  ✓ arXiv: $(length(arxiv_papers)) papers")
        checkpoint["arxiv"] = arxiv_papers
        save_checkpoint(checkpoint)
    end
    append!(all_papers, arxiv_papers)

    # 2. bioRxiv
    if haskey(checkpoint, "biorxiv")
        biorxiv_papers = checkpoint["biorxiv"]
        println("  ↺ bioRxiv: $(length(biorxiv_papers)) papers (from checkpoint)")
    else
        biorxiv_papers = fetch_biorxiv_papers()
        if isempty(biorxiv_papers)
            error("FATAL: bioRxiv returned 0 papers. Aborting to avoid incomplete output.")
        end
        println("  ✓ bioRxiv: $(length(biorxiv_papers)) papers")
        checkpoint["biorxiv"] = biorxiv_papers
        save_checkpoint(checkpoint)
    end
    append!(all_papers, biorxiv_papers)

    # 3. Journal feeds and independent structured fallbacks — parallel
    append!(all_papers, fetch_journal_papers!(checkpoint))

    # 4. CrossRef ISSN journals (no RSS feed available) — green_filter applied
    if haskey(checkpoint, "issn")
        green_issn = checkpoint["issn"]
        println("  ↺ ISSN journals: $(length(green_issn)) papers (from checkpoint)")
    else
        issn_papers = fetch_crossref_issn_papers()
        green_issn = filter(issn_papers) do p
            matches_green_filter(p.authors, p.title, p.abstract)
        end
        println("  ✓ ISSN journals: $(length(green_issn)) papers (green-filtered from $(length(issn_papers)))")
        checkpoint["issn"] = green_issn
        save_checkpoint(checkpoint)
    end
    append!(all_papers, green_issn)

    # All stages complete — delete checkpoint
    delete_checkpoint()
    println("  All stages complete. Checkpoint cleared.")

    # ─── Filter single-author arXiv/bioRxiv papers (unless green author) ───
    before_single = length(all_papers)
    filter!(all_papers) do p
        (p.source == "arXiv" || p.source == "bioRxiv") || return true
        # Multiple authors = comma (arXiv) or semicolon (bioRxiv) in authors string
        (occursin(",", p.authors) || occursin(";", p.authors)) && return true
        # Keep if the single author is a green author
        return !isempty(matching_authors(FETCH_GREEN_INDEX, p.authors; allow_initials=true))
    end
    filtered_single = before_single - length(all_papers)
    filtered_single > 0 && println("  Filtered $filtered_single single-author arXiv/bioRxiv papers.")

    # ─── Cross-source deduplication ───
    before_deduplication = length(all_papers)
    final_list = deduplicate_papers(all_papers)
    removed_duplicates = before_deduplication - length(final_list)
    removed_duplicates > 0 && println("  Removed $removed_duplicates duplicate papers across sources.")

    # No source-specific query or metadata quirk may bypass the newsletter's
    # defining invariant: every paper must have been first published in this
    # edition's seven-day window.
    before_date_gate = length(final_list)
    filter!(p -> publication_is_in_window(p.date), final_list)
    dropped_by_date_gate = before_date_gate - length(final_list)
    dropped_by_date_gate > 0 && println(
        "  Removed $dropped_by_date_gate out-of-window papers at the final publication-date gate."
    )

    sent_keys = previously_sent_paper_keys()
    if !isempty(sent_keys)
        before_repeat_gate = length(final_list)
        filter!(final_list) do p
            all(key -> key ∉ sent_keys, paper_identity_keys(p))
        end
        dropped_repeats = before_repeat_gate - length(final_list)
        dropped_repeats > 0 && println(
            "  Removed $dropped_repeats papers already sent in an earlier edition."
        )
    end
    sort!(final_list; by=p -> p.date, rev=true)

    total_count = length(final_list)

    # Build markdown output
    output_lines = String[]
    for paper in final_list
        push!(output_lines, "### $(paper.title)")
        push!(output_lines, "**Source:** $(paper.source)")
        push!(output_lines, "**Date:** $(Dates.format(DateTime(paper.date, UTC), "yyyy-mm-dd"))")
        push!(output_lines, "**Authors:** $(paper.authors)")
        push!(output_lines, "**Link:** $(paper.link)")
        push!(output_lines, "<details>")
        push!(output_lines, "<summary><strong>Abstract</strong></summary>")
        push!(output_lines, paper.abstract)
        if !isempty(paper.images)
            push!(output_lines, "")
            push!(output_lines, "**Key Images:**")
            for img_url in paper.images
                push!(output_lines, "- ![key image]($img_url)")
            end
        end
        push!(output_lines, "</details>")
        push!(output_lines, "")
        push!(output_lines, "---")
        push!(output_lines, "")
    end

    # Write JSON
    json_list = [Dict("source" => p.source,        "title" => p.title,        "authors" => p.authors,
        "link" => p.link,        "abstract" => p.abstract,        "images" => p.images,
        "date" => Dates.format(DateTime(p.date, UTC), "yyyy-mm-ddTHH:MM:SS+00:00"),
        "doi" => p.doi,
    ) for p in final_list]

    open("papers.json", "w") do f
        JSON3.pretty(f, json_list)
    end

    if !isempty(FETCH_WARNINGS)
        open(FETCH_WARNINGS_FILE, "w") do f
            JSON3.pretty(f, FETCH_WARNINGS)
        end
        println("  Saved $(length(FETCH_WARNINGS)) fetch warning(s) to $FETCH_WARNINGS_FILE.")
    end

    println("\nDone. Found $total_count total unique papers and saved to json.")

    # close HTTP connections before exiting
    try; HTTP.Connections.closeall(); sleep(0.1)
    catch e; end
end

# ─── Entry point ─────────────────────────────────────────────────────────────
if abspath(PROGRAM_FILE) == @__FILE__
    try
        fetch_and_display_papers()
    catch e
        e isa InterruptException && rethrow()
        open("pipeline_status.json", "w") do io
            JSON3.pretty(io, Dict("status" => "failed", "reason" => sprint(showerror, e)))
        end
        rethrow()
    finally
        try; HTTP.Connections.closeall() catch; end
    end
end
