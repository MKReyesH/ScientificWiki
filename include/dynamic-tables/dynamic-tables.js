(() => {
  if (window.__quartoDynamicTablesInit) return;
  window.__quartoDynamicTablesInit = true;

  // Formats a number in the selected unit and optionally wraps it in math delimiters.
  function formatNumber(value, factor, latex) {
    const number = Number(value) * factor;
    if (!Number.isFinite(number)) return value;

    const abs = Math.abs(number);
    if (abs > 0 && (abs < 1e-3 || abs >= 1e4)) {
      const scientific = number.toExponential(2);
      if (!latex) return scientific;
      const [mantissa, exponent] = scientific.split("e");
      return `$${mantissa} \\times 10^{${Number(exponent)}}$`;
    }
    const decimal = String(Number(number.toFixed(4)));
    return latex ? `$${decimal}$` : decimal;
  }

  function formatCellValue(column, value, factor = column.factor) {
    if (value === null || value === undefined || value === "") return "";
    const text = column.type === "number" ? formatNumber(value, factor, column.latexnum) : value;
    return (column.prepend ?? "") + text + (column.append ?? "");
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
    dropdown: (colDef, colCfg, ctx) => {
      const rawValues = [...new Set(ctx.rows.map(row => row[colCfg.field]).filter(Boolean))];
      const options = [{ label: "All", value: "" }];
      if (Array.isArray(colCfg.dropdown)) {
        const accepted = colCfg.dropdown.map(choice => new Set(choice.values));
        const valuesByCell = new Map(rawValues.map(value => [value, value.split(",").map(item => item.trim())]));
        options.push(...colCfg.dropdown.map(({ label }, index) => ({ label, value: String(index) })));
        colDef.headerFilterFunc = (selected, value) =>
          selected === "" || (valuesByCell.get(value)?.some(item => accepted[selected].has(item)) ?? false);
      } else {
        options.push(...rawValues.sort().map(value => ({ label: value, value })));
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
  function evaluateColumns(columns, rows, { width, rows: sourceRows }) {
    const inputs = Array.from({length: width}, (_, index) => `c${index}`);
    const numericColumns = new Map();

    function numericColumn(name) {
      if (!numericColumns.has(name)) {
        const index = Number(name.slice(1));
        const values = sourceRows.map((row, i) => {
          const value = row[index].trim();
          if (value === "") return null;
          const number = Number(value);
          if (!Number.isFinite(number)) {
            throw new Error(`source column ${name} must be numeric (data row ${i + 1} contains "${value}")`);
          }
          return number;
        });
        numericColumns.set(name, values);
      }
      return numericColumns.get(name);
    }

    for (const column of columns) {
      if (!column.formula) continue;
      try {
        const { dependencies, evaluate } = window.MathExpressions.compileExpression(column.formula, inputs);
        const values = dependencies.map(numericColumn);
        rows.forEach((row, index) => {
          const args = values.map(columnValues => columnValues[index]);
          const result = args.includes(null) ? null : evaluate(...args);
          row[column.field] = Number.isFinite(result) ? result : "";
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
          name: config.header ?? headers[config.index],
          unit,
          factor: unit ? config.map[unit] : 1
        };
      });

      if (container.dataset.formulaInputs) {
        evaluateColumns(this.columnConfigs, this.rows, JSON.parse(container.dataset.formulaInputs));
      }

      this.table = null;
      this.init();
    }

    // Collects the math strings for one column.
    columnMath(column, factor = column.factor) {
      if (column.citekey || column.simbad) return [];
      return this.rows
        .map(row => formatCellValue(column, row[column.field], factor))
        .filter(value => MathRenderer.hasMath(value));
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

      const source = this.container.nextElementSibling;
      const renderedCells = new Map();
      if (source?.classList.contains("dynamic-table-rendered-cells")) {
        for (const node of source.children) {
          for (const citation of node.querySelectorAll(".citation[data-cites]")) {
            const link = citation.querySelector('a[role="doc-biblioref"]');
            if (link) {
              link.textContent = citation.dataset.cites;
              citation.replaceChildren(link);
              link._tippy?.setProps({appendTo: () => document.body});
            }
          }
          renderedCells.set(node.dataset.tableCell, node);
        }
        source.remove();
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
          sorter: colCfg.type === "number" ? "number" : "string",
          sorterParams: { alignEmptyValues: "bottom" },
          headerHozAlign: "left"
        };

        colDef.titleFormatter = () => renderTitle(colCfg.name);
        colDef.formatter = cell => {
          const rendered = renderedCells.get(`${cell.getRow().getIndex()}-${colCfg.field}`);
          if (rendered) return rendered;
          const value = formatCellValue(colCfg, cell.getValue());
          if (!colCfg.math || !MathRenderer.hasMath(value)) return document.createTextNode(value);
          return MathRenderer.renderText(document.createElement("span"), value);
        };

        if (colCfg.dropdown) ColumnFeatures.dropdown(colDef, colCfg, this);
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
