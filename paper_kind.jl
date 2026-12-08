module PaperKind

export nonpaper_reason, crossref_research_record

const NONPAPER_TYPES = Set(["component", "dataset", "figure", "table", "image", "audio",
    "video", "software", "peer-review", "grant", "book", "book-chapter", "reference-entry"])
const SUPPLEMENT_TITLE = r"(?i)^(?:(?:electronic\s+)?supplement(?:ary|al)?\s+(?:fig(?:ure)?s?\.?|tables?|information|materials?|data(?:sets?)?|files?|movies?|videos?|appendi(?:x|ces)|text|methods?|results?)\b|supporting\s+(?:information|materials?|data|files?)\b|(?:fig(?:ure)?s?\.?|tables?|movies?|videos?|files?|data(?:sets?)?)\s+S?\d+[a-z]?\b.*\b(?:from|for|of)\b|S\d+\s+(?:fig(?:ure)?s?\.?|tables?|files?|movies?|videos?|data)\b|source\s+data\s+(?:for|from)\b)"
const SUPPLEMENT_SUFFIX = r"(?i)\s[-:–—]\s*(?:supplementary|supplemental|supporting)\s+(?:information|materials?|data|files?)\s*$"
const COMPONENT_DOI = r"(?i)\.(?:s|g|f|t|m|video|supp)\d+(?:\b|$)"
const COMPONENT_PATH = r"(?i)/(?:suppl_file|supplementary(?:[-_]materials?)?|supplements?)/"

function nonpaper_reason(title::AbstractString; doi="", link="", article_type="", subtype="", relation=nothing)::String
    clean = strip(replace(replace(String(title), r"(?s)<[^>]*>" => " "), r"\s+" => " "))
    if occursin(SUPPLEMENT_TITLE, clean) || occursin(SUPPLEMENT_SUFFIX, clean)
        return "supplementary material is not a standalone paper"
    end
    kind = lowercase(strip(string(article_type)))
    kind in NONPAPER_TYPES && return "publication type '$kind' is not a research paper"
    if kind == "posted-content" && lowercase(strip(string(subtype))) != "preprint"
        return "posted content is not identified as a preprint"
    end
    if relation !== nothing
        for (key, values) in pairs(relation)
            normalized = replace(lowercase(string(key)), r"[^a-z]" => "")
            if normalized in ("issupplementto", "ischildof") && values !== nothing && !isempty(values)
                return "record is a supplement or component of another work"
            end
        end
    end
    occursin(COMPONENT_DOI, string(doi)) && return "DOI identifies a supplementary component"
    occursin(COMPONENT_DOI, string(link)) && return "link identifies a supplementary component"
    occursin(COMPONENT_PATH, string(link)) && return "link points to supplementary material"
    return ""
end

function crossref_research_record(item)::Bool
    kind = lowercase(string(get(item, :type, "")))
    # Crossref also indexes datasets, figures and other posted content. Only
    # article records and explicitly identified preprints enter paper selection.
    kind in ("journal-article", "proceedings-article", "posted-content") || return false
    titles = get(item, :title, String[])
    title = isempty(titles) ? "" : string(first(titles))
    return isempty(nonpaper_reason(title;
        doi=get(item, :DOI, ""), link=get(item, :URL, ""), article_type=kind,
        subtype=get(item, :subtype, ""), relation=get(item, :relation, nothing)))
end

end
