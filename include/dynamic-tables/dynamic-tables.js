(() => {
  if (window.__quartoDynamicTablesInit) return;
  window.__quartoDynamicTablesInit = true;

  const ENTRY_JOINER = ", ";

  // Formats numeric values for display.
  function formatNumber(number) {
    const abs = Math.abs(number);
    return abs > 0 && (abs < 1e-3 || abs >= 1e4)
      ? number.toExponential(2)
      : String(Number(number.toFixed(4)));
  }

  function compileDisplay(template, column) {
    const context = `col ${column.index}, display`;
    const parts = [];
    let offset = 0;
    let scientific = false;
    let scientificDigits;
    let needsNumber = false;

    for (const match of template.matchAll(/\{value([^{}]*)\}/g)) {
      const options = /^(?:\.sci\.([me]))?(?:,(\d+))?$/.exec(match[1]);
      if (!options) throw new Error(`${context}: invalid placeholder ${match[0]}`);
      const [, component, precision] = options;
      const digits = precision === undefined ? undefined : Number(precision);
      if (digits > 100 || (component === "e" && digits !== undefined)) {
        throw new Error(`${context}: invalid decimal precision in ${match[0]}`);
      }
      if (component === "m" && digits !== undefined) {
        if (scientificDigits !== undefined && scientificDigits !== digits) {
          throw new Error(`${context}: use one mantissa precision per template`);
        }
        scientificDigits = digits;
      }
      scientific ||= component !== undefined;
      needsNumber ||= component !== undefined || digits !== undefined;
      parts.push({ before: template.slice(offset, match.index), component, digits });
      offset = match.index + match[0].length;
    }

    if (!parts.length) throw new Error(`${context}: expected a {value} placeholder`);
    if (column.markup && (parts.length !== 1 || needsNumber)) {
      throw new Error(`${context}: inline Markdown requires one bare {value} placeholder`);
    }
    if (needsNumber && (column.type !== "number" || (column.list && !column.display_separator))) {
      throw new Error(`${context}: numeric placeholders require a number or a per-entry display on a numeric list`);
    }
    return { parts, after: template.slice(offset), scientific, scientificDigits: scientificDigits ?? 2, needsNumber };
  }

  function formatValue(column, value, factor, display) {
    if (value === null || value === undefined || value === "") return "";
    const number = column.type === "number" ? Number(value) * factor : NaN;
    const numeric = Number.isFinite(number);
    if (!display) return numeric ? formatNumber(number) : String(value);
    if (display.needsNumber && !numeric) return String(value);

    const bare = numeric && factor !== 1 ? String(number) : String(value);
    return applyDisplay(display, bare, number);
  }

  function applyDisplay(display, bare, number) {
    const [mantissa, exponent] = display.scientific
      ? number.toExponential(display.scientificDigits).split("e")
      : [];
    return display.parts.map(({ before, component, digits }) => {
      if (component === "m") return before + mantissa;
      if (component === "e") return before + Number(exponent);
      return before + (digits === undefined ? bare : number.toFixed(digits));
    }).join("") + display.after;
  }

  function formatCellValue(column, value, factor = column.factor) {
    const { display, display_separator: separator } = column;
    if (!Array.isArray(value) && !separator) return formatValue(column, value, factor, display);
    const entries = Array.isArray(value) ? value
      : String(value ?? "").split(separator).map(item => item.trim()).filter(Boolean);
    const joined = entries.map(item => formatValue(column, item, factor, separator ? display : undefined))
      .filter(Boolean).join(ENTRY_JOINER);
    return display && !separator && joined ? applyDisplay(display, joined) : joined;
  }

  // Decorates rendered entries without replacing the links and spans produced by Quarto.
  function formatRenderedCell(node, column) {
    const entries = Array.from(node.children);
    const { display, display_separator: separator } = column;
    const wrap = target => {
      target.prepend(renderCellText(display.parts[0].before, column.math));
      target.append(renderCellText(display.after, column.math));
    };
    node.replaceChildren();
    entries.forEach((entry, index) => {
      if (display && separator) wrap(entry);
      if (index > 0) node.append(ENTRY_JOINER);
      node.append(entry);
    });
    if (display && !separator) wrap(node);
  }

  function cellEntries(value) {
    return Array.isArray(value) ? value : [value];
  }

  // Compares list entries in order using the column's type.
  function sortLists(numeric) {
    return (a, b, _aRow, _bRow, _column, direction) => {
      if (!a.length) return b.length ? (direction === "asc" ? 1 : -1) : 0;
      if (!b.length) return direction === "asc" ? -1 : 1;
      for (let i = 0; i < Math.min(a.length, b.length); i++) {
        const difference = numeric ? Number(a[i]) - Number(b[i])
          : String(a[i]).localeCompare(String(b[i]));
        if (difference) return difference;
      }
      return a.length - b.length;
    };
  }

  function renderCellText(value, math) {
    if (!math || !MathRenderer.hasMath(value)) return document.createTextNode(value);
    return MathRenderer.renderText(document.createElement("span"), value);
  }

  function renderTitle(value) {
    const label = document.createElement("span");
    MathRenderer.renderText(label, value);
    return label;
  }

  // Builds a unified Bootstrap-styled select control for header filters and unit switchers
  function createSelectMenu(options, onChange, selectedValue = "") {
    const select = document.createElement("select");
    select.className = "form-select form-select-sm tabulator-unified-select";

    options.forEach(opt => {
      const optionEl = document.createElement("option");
      const val = typeof opt === "object" ? opt.value : opt;
      const lbl = typeof opt === "object" ? opt.label : opt;
      optionEl.value = val;
      optionEl.textContent = lbl;
      if (String(val) === String(selectedValue)) optionEl.selected = true;
      select.appendChild(optionEl);
    });

    select.addEventListener("click", e => e.stopPropagation());
    select.addEventListener("change", e => onChange(e.target.value));
    return select;
  }

  // Header controls composed with the column's display formatter.
  const ColumnFeatures = {
    filter: (colDef, colCfg, ctx) => {
      const options = [{ label: "All", value: "" }];
      if (Array.isArray(colCfg.filter)) {
        const accepted = colCfg.filter.map(choice => new Set(choice.values));
        options.push(...colCfg.filter.map(({ label }, index) => ({ label, value: String(index) })));
        colDef.headerFilterFunc = (selected, value) =>
          selected === "" || cellEntries(value).some(item => accepted[selected].has(String(item)));
      } else {
        const values = [...new Set(ctx.rows.flatMap(row => cellEntries(row[colCfg.field]))
          .map(value => String(value ?? "")).filter(Boolean))].sort();
        options.push(...values.map(value => ({ label: value, value })));
        colDef.headerFilterFunc = (selected, value) =>
          selected === "" || cellEntries(value).some(item => String(item) === selected);
      }
      colDef.headerFilter = (cell, onRendered, success) => createSelectMenu(options, success);
    },

    units: (colDef, colCfg, ctx) => {
      colDef.titleFormatter = () => {
        const wrap = document.createElement("div");
        wrap.className = "tabulator-title-wrap";

        const label = renderTitle(colCfg.name);
        label.className = "fw-bold";
        wrap.appendChild(label);

        const select = createSelectMenu(
          colCfg.units,
          async (unit) => {
            const factor = colCfg.map[unit];
            if (colCfg.math) {
              await MathRenderer.prepare(ctx.columnMath(colCfg, factor));
            }
            if (select.value !== unit) return;
            colCfg.unit = unit;
            colCfg.factor = factor;
            ctx.table.redraw(true);
          },
          colCfg.unit
        );

        wrap.appendChild(select);
        return wrap;
      };
    }
  };

  // Computes numeric columns once, before Tabulator sorts or filters the rows.
  function evaluateColumns(columns, rows) {
    const { check, compile, createScope } = window.MathExpressions;
    const scope = createScope(["input"]);
    for (const column of columns) {
      if (!column.formula) continue;
      try {
        const expression = column.formula.replaceAll("{input}", "input");
        if (/\binput\b/.test(column.formula.replaceAll("{input}", ""))) {
          throw new Error("use {input} for the current entry");
        }
        check(expression, scope);
        const evaluate = compile(["input"], `return (${expression});`);
        rows.forEach((row, index) => {
          const transform = value => {
            if (value.trim() === "") return "";
            const input = Number(value);
            if (!Number.isFinite(input)) throw new Error(`data row ${index + 1} contains "${value}" instead of a number`);
            const result = evaluate(input);
            return Number.isFinite(result) ? result : "";
          };
          const value = row[column.field];
          row[column.field] = Array.isArray(value) ? value.map(transform).filter(item => item !== "") : transform(value);
        });
      } catch (error) {
        throw new Error(`col ${column.index}, value=${column.formula}: ${error.message}`);
      }
    }
  }

  // Controller managing Tabulator lifecycle and table-specific rendering.
  class TabulatorTableController {
    constructor(container) {
      this.container = container;
      const headers = JSON.parse(container.dataset.headers);
      this.rows = JSON.parse(container.dataset.rows);
      this.perPage = parseInt(container.dataset.perpage, 10);
      this.searchable = container.dataset.searchable !== "false";
      this.sortable = container.dataset.sortable !== "false";

      this.columnConfigs = JSON.parse(container.dataset.columns).map(config => {
        const unit = config.units?.[0];
        return {
          ...config,
          display: config.display === undefined ? undefined : compileDisplay(config.display, config),
          name: headers[config.index],
          unit,
          factor: unit ? config.map[unit] : 1
        };
      });

      if (this.columnConfigs.some(column => column.formula)) evaluateColumns(this.columnConfigs, this.rows);

      this.renderedCells = new Map();
      const source = container.nextElementSibling;
      if (source?.classList.contains("dynamic-table-rendered-cells")) {
        for (const node of source.children) this.renderedCells.set(node.dataset.tableCell, node);
        this.renderedSource = source;
      }

      this.table = null;
      this.init();
    }

    // Collects the math strings for one column.
    columnMath(column, factor = column.factor) {
      const values = [];
      for (const row of this.rows) {
        if (!this.renderedCells.has(`${row.id}-${column.field}`)) {
          values.push(formatCellValue(column, row[column.field], factor));
        }
      }
      if (column.markup && column.display) {
        values.push(column.display.parts[0].before, column.display.after);
      }
      return values.filter(value => MathRenderer.hasMath(value));
    }

    // Hides the pagination footer when all active rows fit within the current page size
    syncPagination() {
      if (!this.table) return;
      const footer = this.table.element?.querySelector(".tabulator-footer");
      if (!footer) return;

      const activeRows = this.table.getDataCount("active");
      const pageSize = this.table.getPageSize();
      footer.style.display = activeRows > pageSize ? "" : "none";
    }

    // Synchronizes pagination visibility and multi-line row borders
    syncUI() {
      this.syncPagination();
      this.table?.getRows("visible").forEach(row => row.normalizeHeight());
    }

    // Initializes math cache, Tabulator instance, and search filter
    async init() {
      const math = this.columnConfigs.filter(column => column.math).flatMap(column => {
        const values = this.columnMath(column);
        if (MathRenderer.hasMath(column.name)) values.push(column.name);
        return values;
      });
      if (math.length > 0) await MathRenderer.prepare(math);

      if (this.renderedCells.size) {
        const columns = new Map(this.columnConfigs.map(column => [column.field, column]));
        for (const [id, node] of this.renderedCells) {
          for (const link of node.querySelectorAll('a[role="doc-biblioref"]')) {
            link._tippy?.setProps({appendTo: () => document.body});
          }
          formatRenderedCell(node, columns.get(id.slice(id.indexOf("-") + 1)));
        }
        this.renderedSource.remove();
      }

      let searchInput = null;
      if (this.searchable) {
        const topBar = document.createElement("div");
        topBar.className = "d-flex justify-content-between align-items-center mb-2 flex-wrap gap-2";
        topBar.innerHTML = '<input type="text" class="form-control form-control-sm tabulator-search-input" style="width:220px;" placeholder="Search table...">';
        this.container.appendChild(topBar);
        searchInput = topBar.querySelector(".tabulator-search-input");
      }

      const tableDiv = document.createElement("div");
      this.container.appendChild(tableDiv);

      const columns = this.columnConfigs.map(colCfg => {
        const colDef = {
          title: colCfg.name,
          field: colCfg.field,
          maxWidth: 320,
          headerSort: colCfg.sortable !== undefined ? colCfg.sortable : this.sortable,
          sorter: colCfg.list ? sortLists(colCfg.type === "number") : colCfg.type,
          sorterParams: { alignEmptyValues: "bottom" },
          headerHozAlign: "left"
        };

        colDef.titleFormatter = () => renderTitle(colCfg.name);
        colDef.formatter = cell => {
          const rendered = this.renderedCells.get(`${cell.getRow().getIndex()}-${colCfg.field}`);
          if (rendered) return rendered;
          return renderCellText(formatCellValue(colCfg, cell.getValue()), colCfg.math);
        };

        if (colCfg.filter) ColumnFeatures.filter(colDef, colCfg, this);
        if (colCfg.units) ColumnFeatures.units(colDef, colCfg, this);

        return colDef;
      });

      this.table = new Tabulator(tableDiv, {
        data: this.rows,
        columns: columns,
        layout: "fitData",
        renderVertical: "basic",
        responsiveLayout: false,
        pagination: "local",
        paginationSize: this.perPage,
        paginationSizeSelector: [10, 15, 25, 50],
        movableColumns: false
      });

      this.table.on("renderComplete", () => this.syncUI());

      if (searchInput) {
        let searchTimer = null;
        const fields = this.columnConfigs.map(c => c.field);
        const rowSearchIndex = new WeakMap();
        const getRowText = (row) => {
          let text = rowSearchIndex.get(row);
          if (text === undefined) {
            text = fields.map(f => row[f] ?? "").join("\0").toLowerCase();
            rowSearchIndex.set(row, text);
          }
          return text;
        };

        searchInput.addEventListener("input", (e) => {
          clearTimeout(searchTimer);
          const query = e.target.value.toLowerCase().trim();
          searchTimer = setTimeout(() => {
            if (query === "") {
              this.table.clearFilter();
            } else {
              this.table.setFilter(data => getRowText(data).includes(query));
            }
          }, 150);
        });
      }
    }
  }

  function initDynamicTables() {
    document.querySelectorAll(".tabulator-container-wrap").forEach(container => {
      try {
        new TabulatorTableController(container);
      } catch (error) {
        const message = document.createElement("p");
        message.className = "text-danger";
        message.textContent = `Cannot render table: ${error.message}`;
        container.replaceChildren(message);
      }
    });
  }

  if (document.readyState === "loading") {
    window.addEventListener("DOMContentLoaded", initDynamicTables, {once: true});
  } else {
    initDynamicTables();
  }
})();
