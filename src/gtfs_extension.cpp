#define DUCKDB_EXTENSION_MAIN

#include "gtfs_extension.hpp"
#include "gtfs_sql.hpp"
#include "duckdb/function/function_set.hpp"
#include "duckdb/function/pragma_function.hpp"
#include "duckdb/function/table_function.hpp"
#include "duckdb/parser/parser.hpp"
#include "duckdb/parser/statement/create_statement.hpp"
#include "duckdb/parser/parsed_data/create_macro_info.hpp"
#include "duckdb/common/file_system.hpp"
#include "duckdb/common/string_util.hpp"

namespace duckdb {

static bool IsMacro(SQLStatement &statement) {
	if (statement.type != StatementType::CREATE_STATEMENT) {
		return false;
	}
	auto type = statement.Cast<CreateStatement>().info->type;
	return type == CatalogType::MACRO_ENTRY || type == CatalogType::TABLE_MACRO_ENTRY;
}

// DuckDB 2.0 replaced the default Parser constructor and CreateInfo::schema. The browser build still targets
// DuckDB-WASM 1.4, so each helper picks the API that the DuckDB being compiled against provides.
template <class PARSER>
static auto CreateParser(int) -> decltype(PARSER::GetBuiltinParser()) {
	return PARSER::GetBuiltinParser();
}

template <class PARSER>
static PARSER CreateParser(...) {
	return PARSER();
}

template <class INFO>
static auto UseDefaultSchema(INFO &info, int) -> decltype(info.SetSchema(DEFAULT_SCHEMA)) {
	return info.SetSchema(DEFAULT_SCHEMA);
}

template <class INFO>
static void UseDefaultSchema(INFO &info, ...) {
	info.schema = DEFAULT_SCHEMA;
}

static string QuoteLiteral(const string &text) {
	return "'" + StringUtil::Replace(text, "'", "''") + "'";
}

static string DatasetStatements(const char *sql) {
	auto parser = CreateParser<Parser>(0);
	parser.ParseQuery(sql);
	string result;
	for (auto &statement : parser.statements) {
		if (!IsMacro(*statement)) {
			result += statement->query + ";\n";
		}
	}
	return result;
}

static string PrepareDataset(ClientContext &, const FunctionParameters &) {
	return DatasetStatements(GTFS_LOAD_SQL);
}

static string InitializeDataset(ClientContext &, const FunctionParameters &) {
	return DatasetStatements(GTFS_LOAD_SQL) + DatasetStatements(GTFS_INIT_SQL);
}

static string normalize_stops(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_STOPS_SQL;
}

static string normalize_pathways(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_PATHWAYS_SQL;
}

static string empty_pathways(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_PATHWAYS_SQL;
}

static string normalize_routes(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_ROUTES_SQL;
}

static string empty_routes(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_ROUTES_SQL;
}

static string normalize_trips(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_TRIPS_SQL;
}

static string empty_trips(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_TRIPS_SQL;
}

static string normalize_stop_times(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_STOP_TIMES_SQL;
}

static string empty_stop_times(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_STOP_TIMES_SQL;
}

static string normalize_shapes(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_SHAPES_SQL;
}

static string empty_shapes(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_SHAPES_SQL;
}

static string normalize_calendar(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_CALENDAR_SQL;
}

static string empty_calendar(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_CALENDAR_SQL;
}

static string normalize_calendar_dates(ClientContext &, const FunctionParameters &) {
	return GTFS_NORMALIZE_CALENDAR_DATES_SQL;
}

static string empty_calendar_dates(ClientContext &, const FunctionParameters &) {
	return GTFS_EMPTY_CALENDAR_DATES_SQL;
}

static string drop(ClientContext &, const FunctionParameters &) {
	return GTFS_DROP_SQL;
}

static string add_geometry(ClientContext &, const FunctionParameters &) {
	return GTFS_ADD_GEOMETRY_SQL;
}

static string prepare_route_cache(ClientContext &, const FunctionParameters &) {
	return GTFS_PREPARE_ROUTE_CACHE_SQL;
}

static string reset_route_cache(ClientContext &, const FunctionParameters &) {
	return GTFS_RESET_ROUTE_CACHE_SQL;
}

static string route_cache_version(ClientContext &, const FunctionParameters &) {
	return GTFS_ROUTE_CACHE_VERSION_SQL;
}

struct GtfsSourceFile {
	const char *table;
	const char *normalize;
	const char *empty;
};

static const GtfsSourceFile GTFS_SOURCE_FILES[] = {
    {"stops", GTFS_NORMALIZE_STOPS_SQL, nullptr},
    {"pathways", GTFS_NORMALIZE_PATHWAYS_SQL, GTFS_EMPTY_PATHWAYS_SQL},
    {"routes", GTFS_NORMALIZE_ROUTES_SQL, GTFS_EMPTY_ROUTES_SQL},
    {"trips", GTFS_NORMALIZE_TRIPS_SQL, GTFS_EMPTY_TRIPS_SQL},
    {"stop_times", GTFS_NORMALIZE_STOP_TIMES_SQL, GTFS_EMPTY_STOP_TIMES_SQL},
    {"shapes", GTFS_NORMALIZE_SHAPES_SQL, GTFS_EMPTY_SHAPES_SQL},
    {"calendar", GTFS_NORMALIZE_CALENDAR_SQL, GTFS_EMPTY_CALENDAR_SQL},
    {"calendar_dates", GTFS_NORMALIZE_CALENDAR_DATES_SQL, GTFS_EMPTY_CALENDAR_DATES_SQL},
};

static string ImportDataset(ClientContext &context, const FunctionParameters &parameters) {
	auto directory = parameters.values[0].IsNull() ? string() : StringValue::Get(parameters.values[0]);
	auto &fs = FileSystem::GetFileSystem(context);
	string result = DatasetStatements(GTFS_LOAD_SQL) + GTFS_DROP_SQL + "\n";
	for (auto &file : GTFS_SOURCE_FILES) {
		auto name = string(file.table) + ".txt";
		auto path = directory.empty() ? name : fs.JoinPath(directory, name);
		if (!fs.FileExists(path)) {
			if (!file.empty) {
				throw InvalidInputException("gtfs_import: required file %s was not found", path);
			}
			result += string(file.empty) + "\n";
			continue;
		}
		result += "CREATE OR REPLACE TEMP TABLE " + string(file.table) + "_raw AS SELECT * FROM read_csv_auto(" +
		          QuoteLiteral(path) + ", all_varchar=true, null_padding=true, quote='\"', ignore_errors=true);\n";
		result += string(file.normalize) + "\n";
	}
	return result + InitializeDataset(context, parameters);
}

// PRAGMA gtfs_validate(directory[, date]) runs the validate_* statement sections (docs/validation-internals.md):
// schema, begin, one load or missing section per validated file, then finish, whose last statement is the result.
struct GtfsValidatedFile {
	const char *table;
	bool required;
};

static const GtfsValidatedFile GTFS_VALIDATED_FILES[] = {
    {"stops", false},     {"pathways", false}, {"routes", true},    {"trips", true},
    {"stop_times", true}, {"shapes", false},   {"calendar", false}, {"calendar_dates", false},
};

// YYYY-MM-DD naming a real day of the proleptic Gregorian calendar (DuckDB's DATE), so '2026-02-30' is refused here
// rather than when the begin statement casts it.
static bool IsIsoDate(const string &text) {
	if (text.size() != 10 || text[4] != '-' || text[7] != '-') {
		return false;
	}
	for (idx_t i = 0; i < text.size(); i++) {
		if (i != 4 && i != 7 && (text[i] < '0' || text[i] > '9')) {
			return false;
		}
	}
	int year = (text[0] - '0') * 1000 + (text[1] - '0') * 100 + (text[2] - '0') * 10 + (text[3] - '0');
	int month = (text[5] - '0') * 10 + (text[6] - '0');
	int day = (text[8] - '0') * 10 + (text[9] - '0');
	static const int DAYS_IN_MONTH[] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
	if (month < 1 || month > 12 || day < 1) {
		return false;
	}
	bool leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
	return day <= DAYS_IN_MONTH[month - 1] + (month == 2 && leap ? 1 : 0);
}

// One section of the statements PRAGMA gtfs_validate runs: its kind (schema, begin, load, missing or finish), the file
// of a load or missing section (empty otherwise) and its SQL, placeholders replaced. gtfs_validate_sql returns one row
// per statement in the same shape.
struct GtfsValidateSection {
	GtfsValidateSection(string kind_p, string file_p, string sql_p)
	    : kind(std::move(kind_p)), file(std::move(file_p)), sql(std::move(sql_p)) {
	}

	string kind;
	string file;
	string sql;
};

// The sections PRAGMA gtfs_validate and gtfs_validate_sql run for the same arguments, in order. `function` names the
// caller in error messages.
static vector<GtfsValidateSection> ValidateSections(ClientContext &context, const string &function,
                                                    const vector<Value> &values) {
	if (values[0].IsNull()) {
		throw InvalidInputException("%s: the directory must not be NULL", function);
	}
	auto directory = StringValue::Get(values[0]);
	if (values.size() > 2) {
		throw InvalidInputException("%s takes a directory and an optional date (YYYY-MM-DD)", function);
	}
	string date = "current_date";
	if (values.size() == 2 && !values[1].IsNull()) {
		auto text = StringValue::Get(values[1]);
		if (!IsIsoDate(text)) {
			throw InvalidInputException("%s: the date must be YYYY-MM-DD, got %s", function, text);
		}
		date = "DATE " + QuoteLiteral(text);
	}
	// read_blob reads a path with *, ? or [ as a glob pattern, which can match another directory's files instead.
	// Outside Windows its glob also reads a backslash as an escape, so every file would read as missing.
#ifdef _WIN32
	const string pattern_characters = "*?[";
	const string pattern_names = "*, ? or [";
#else
	const string pattern_characters = "*?[\\";
	const string pattern_names = "*, ?, [ or \\";
#endif
	if (directory.find_first_of(pattern_characters) != string::npos) {
		throw InvalidInputException("%s: %s has %s, which DuckDB reads as a file pattern", function, directory,
		                            pattern_names);
	}
	auto &fs = FileSystem::GetFileSystem(context);
	vector<string> paths;
	vector<uint8_t> present;
	bool any_present = false;
	for (auto &file : GTFS_VALIDATED_FILES) {
		auto name = string(file.table) + ".txt";
		paths.push_back(directory.empty() ? name : fs.JoinPath(directory, name));
		present.push_back(fs.FileExists(paths.back()));
		any_present = any_present || present.back();
	}
	// A typo or a file path would otherwise validate as a feed with every file missing. Only checked when no file was
	// found, so file systems that serve files without directories (DuckDB-WASM registered files) still work.
	if (!any_present && !directory.empty() && !fs.DirectoryExists(directory)) {
		throw InvalidInputException("%s: %s is not a directory", function, directory);
	}
	// Fixed placeholders first; the user-supplied directory and paths last, so their text is never rescanned. The
	// sections keep placeholders out of comments (test_validation.py checks), so a newline in a path stays in a string.
	vector<GtfsValidateSection> sections;
	auto begin = StringUtil::Replace(GTFS_VALIDATE_BEGIN_SQL, "{{DATE}}", date);
	sections.emplace_back("schema", string(), GTFS_VALIDATE_SCHEMA_SQL);
	sections.emplace_back("begin", string(), StringUtil::Replace(begin, "{{DIRECTORY}}", QuoteLiteral(directory)));
	for (idx_t i = 0; i < paths.size(); i++) {
		auto &file = GTFS_VALIDATED_FILES[i];
		auto name = string(file.table) + ".txt";
		auto &path = paths[i];
		string section = present[i] ? GTFS_VALIDATE_LOAD_SQL : GTFS_VALIDATE_MISSING_SQL;
		section = StringUtil::Replace(section, "{{TABLE}}", file.table);
		section = StringUtil::Replace(section, "{{FILE}}", QuoteLiteral(name));
		section = StringUtil::Replace(section, "{{REQUIRED}}", file.required ? "true" : "false");
		section = StringUtil::Replace(section, "{{PATH}}", QuoteLiteral(path));
		sections.emplace_back(present[i] ? "load" : "missing", name, section);
	}
	sections.emplace_back("finish", string(), GTFS_VALIDATE_FINISH_SQL);
	return sections;
}

static string ValidateDataset(ClientContext &context, const FunctionParameters &parameters) {
	auto sections = ValidateSections(context, "gtfs_validate", parameters.values);
	string result;
	for (idx_t i = 0; i < sections.size(); i++) {
		result += i == 0 ? sections[i].sql : "\n" + sections[i].sql;
	}
	return result;
}

// One parsed statement's text, from its first token to its semicolon. Depending on the DuckDB version, the parser's
// text of a statement starts with the comments before it, and stops before its semicolon or runs on over the comments
// after it. The tokenizer finds where the statement starts and ends, since a path can hold ';', '--' or a line break.
static string StatementText(const string &query) {
	optional_idx first;
	optional_idx last;
	// Where the comments after the last token start, if any.
	optional_idx trailing;
	for (auto &token : Parser::Tokenize(query)) {
		if (token.type == SimplifiedTokenType::SIMPLIFIED_TOKEN_COMMENT) {
			if (first.IsValid() && !trailing.IsValid()) {
				trailing = token.start;
			}
			continue;
		}
		if (!first.IsValid()) {
			first = token.start;
		}
		last = token.start;
		trailing = optional_idx();
	}
	if (!first.IsValid()) {
		throw InternalException("gtfs_validate_sql: a parsed statement has no token");
	}
	if (query[last.GetIndex()] == ';') {
		return query.substr(first.GetIndex(), last.GetIndex() + 1 - first.GetIndex());
	}
	// DuckDB 1.4 ends the text of each statement but the last right before its semicolon.
	auto end = trailing.IsValid() ? trailing.GetIndex() : query.size();
	auto text = query.substr(first.GetIndex(), end - first.GetIndex());
	StringUtil::RTrim(text);
	return text + ";";
}

struct GtfsValidateSqlData : public TableFunctionData {
	vector<GtfsValidateSection> statements;

	unique_ptr<FunctionData> Copy() const override {
		auto result = make_uniq<GtfsValidateSqlData>();
		result->statements = statements;
		return std::move(result);
	}

	bool Equals(const FunctionData &other_p) const override {
		auto &other = other_p.Cast<GtfsValidateSqlData>();
		if (other.statements.size() != statements.size()) {
			return false;
		}
		for (idx_t i = 0; i < statements.size(); i++) {
			auto &a = statements[i];
			auto &b = other.statements[i];
			if (a.kind != b.kind || a.file != b.file || a.sql != b.sql) {
				return false;
			}
		}
		return true;
	}
};

struct GtfsValidateSqlState : public GlobalTableFunctionState {
	idx_t next = 0;
};

// gtfs_validate_sql(directory[, date]): the statements PRAGMA gtfs_validate runs with the same arguments, one row each,
// so that a client can run each in its own transaction. The checks and the statements are done here, once per query.
// DuckDB 1.4 passes the column names as strings and DuckDB 2.0 as Identifiers: NAME is deduced from
// table_function_bind_t.
template <class NAME>
static unique_ptr<FunctionData> ValidateSqlBind(ClientContext &context, TableFunctionBindInput &input,
                                                vector<LogicalType> &return_types, vector<NAME> &names) {
	auto result = make_uniq<GtfsValidateSqlData>();
	for (auto &section : ValidateSections(context, "gtfs_validate_sql", input.inputs)) {
		auto parser = CreateParser<Parser>(0);
		parser.ParseQuery(section.sql);
		for (auto &statement : parser.statements) {
			result->statements.emplace_back(section.kind, section.file, StatementText(statement->query));
		}
	}
	names.emplace_back("step");
	return_types.emplace_back(LogicalType::BIGINT);
	names.emplace_back("section");
	return_types.emplace_back(LogicalType::VARCHAR);
	names.emplace_back("file");
	return_types.emplace_back(LogicalType::VARCHAR);
	names.emplace_back("sql");
	return_types.emplace_back(LogicalType::VARCHAR);
	return std::move(result);
}

static unique_ptr<GlobalTableFunctionState> ValidateSqlInit(ClientContext &, TableFunctionInitInput &) {
	return make_uniq<GtfsValidateSqlState>();
}

// DuckDB 2.0 appends each value to its output vector, which also sizes the chunk. DuckDB 1.4 writes each value at its
// row, then the chunk's cardinality is set.
template <class CHUNK>
static auto WriteRow(CHUNK &out, idx_t, const vector<Value> &values, int) -> decltype(out.data[0].Append(values[0])) {
	for (idx_t i = 0; i < values.size(); i++) {
		out.data[i].Append(values[i]);
	}
}

template <class CHUNK>
static void WriteRow(CHUNK &output, idx_t row, const vector<Value> &values, ...) {
	for (idx_t i = 0; i < values.size(); i++) {
		output.data[i].SetValue(row, values[i]);
	}
	output.SetCardinality(row + 1);
}

static void ValidateSqlScan(ClientContext &, TableFunctionInput &input, DataChunk &output) {
	auto &statements = input.bind_data->Cast<GtfsValidateSqlData>().statements;
	auto &state = input.global_state->Cast<GtfsValidateSqlState>();
	for (idx_t row = 0; row < STANDARD_VECTOR_SIZE && state.next < statements.size(); row++) {
		auto &statement = statements[state.next];
		state.next++;
		auto file = statement.file.empty() ? Value(LogicalType::VARCHAR) : Value(statement.file);
		WriteRow(output, row,
		         {Value::BIGINT(NumericCast<int64_t>(state.next)), Value(statement.kind), file, Value(statement.sql)},
		         0);
	}
}

static void LoadInternal(ExtensionLoader &loader) {
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_prepare_route_cache", prepare_route_cache));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_reset_route_cache", reset_route_cache));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_route_cache_version", route_cache_version));

	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_stops", normalize_stops));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_pathways", normalize_pathways));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_pathways", empty_pathways));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_routes", normalize_routes));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_routes", empty_routes));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_trips", normalize_trips));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_trips", empty_trips));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_stop_times", normalize_stop_times));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_stop_times", empty_stop_times));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_shapes", normalize_shapes));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_shapes", empty_shapes));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_calendar", normalize_calendar));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_calendar", empty_calendar));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_normalize_calendar_dates", normalize_calendar_dates));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_empty_calendar_dates", empty_calendar_dates));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_drop", drop));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_add_geometry", add_geometry));

	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_prepare", PrepareDataset));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_init", InitializeDataset));
	loader.RegisterFunction(PragmaFunction::PragmaStatement("gtfs_refresh", InitializeDataset));
	loader.RegisterFunction(PragmaFunction::PragmaCall("gtfs_import", ImportDataset, {LogicalType::VARCHAR}));
	loader.RegisterFunction(
	    PragmaFunction::PragmaCall("gtfs_validate", ValidateDataset, {LogicalType::VARCHAR}, LogicalType::VARCHAR));
	TableFunctionSet validate_sql("gtfs_validate_sql");
	validate_sql.AddFunction(
	    TableFunction("gtfs_validate_sql", {LogicalType::VARCHAR}, ValidateSqlScan, ValidateSqlBind, ValidateSqlInit));
	validate_sql.AddFunction(TableFunction("gtfs_validate_sql", {LogicalType::VARCHAR, LogicalType::VARCHAR},
	                                       ValidateSqlScan, ValidateSqlBind, ValidateSqlInit));
	loader.RegisterFunction(validate_sql);
	for (auto sql : {GTFS_LOAD_SQL, GTFS_INIT_SQL, GTFS_REROUTE_SQL, GTFS_SONIFY_SQL, GTFS_VALIDATE_COMMON_SQL,
	                 GTFS_VALIDATE_REGISTRY_SQL, GTFS_VALIDATE_CORE_SQL, GTFS_VALIDATE_RULES_STOPS_SQL,
	                 GTFS_VALIDATE_RULES_STOP_TIMES_SQL, GTFS_VALIDATE_RULES_ROUTES_CALENDAR_SQL,
	                 GTFS_VALIDATE_RULES_SHAPES_SQL, GTFS_VALIDATE_RULES_GENERATED_SQL, GTFS_VALIDATE_FIXES_SQL}) {
		auto parser = CreateParser<Parser>(0);
		parser.ParseQuery(sql);
		for (auto &statement : parser.statements) {
			if (!IsMacro(*statement)) {
				continue;
			}
			auto &info = statement->Cast<CreateStatement>().info->Cast<CreateMacroInfo>();
			UseDefaultSchema(info, 0);
			info.internal = true;
			loader.RegisterFunction(info);
		}
	}
}

void GtfsExtension::Load(ExtensionLoader &loader) {
	LoadInternal(loader);
}

std::string GtfsExtension::Name() {
	return "gtfs";
}

std::string GtfsExtension::Version() const {
#ifdef EXT_VERSION_GTFS
	return EXT_VERSION_GTFS;
#else
	return "";
#endif
}

} // namespace duckdb

extern "C" {

DUCKDB_CPP_EXTENSION_ENTRY(gtfs, loader) {
	duckdb::LoadInternal(loader);
}
}
