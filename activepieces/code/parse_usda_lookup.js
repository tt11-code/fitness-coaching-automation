// Gym - Parse, step_6 "Look up new foods in USDA FoodData Central (max 10)"
// Inputs: missing     = {{step_4['output'].rows[0].missing_foods}}
//         fdc_api_key = your FoodData Central key (DEMO_KEY is heavily rate-limited)
// Never throws: problems are returned as flags so gym_apply_parse sets status = 'needs_review'.
const CAP = 10;
const MASS = new Set(['g','gram','gr','kg','kilogram','mg','oz','ounce','lb','pound']);
const VOLUME = { ml:'ml', milliliter:'ml', millilitre:'ml', l:'l', liter:'l', litre:'l', tsp:'tsp', teaspoon:'tsp',
  tbsp:'tbsp', tablespoon:'tbsp', cup:'cup', 'fl oz':'fl oz', fl_oz:'fl oz', 'fluid ounce':'fl oz' };
// Same rule as gym_unit_norm in the database: lower-case, trim, drop a trailing "." then a trailing "s".
const canon = (u) => String(u || '').toLowerCase().trim().replace(/\.$/, '').replace(/s$/, '');
const r2 = (x) => Math.round(x * 100) / 100;

function nutrient(food, numbers, unit) {
  for (const n of numbers) {
    const hit = (food.foodNutrients || []).find(z =>
      String(z.nutrientNumber) === n && z.value != null &&
      (!unit || String(z.unitName || '').toLowerCase() === unit));
    if (hit) return Number(hit.value);
  }
  return null;
}

// Grams in one `word` ("1 egg", "1 cup, cooked"), preferring the plainest, then the medium, portion.
function portionGrams(portions, word) {
  const w = word.replace(/[^a-z0-9 ]/g, '');
  if (!w) return null;
  const has = new RegExp('\\b' + w + '(s|es)?\\b');
  const hits = portions.filter(p => has.test(p.text));
  const hit = hits.find(p => p.text === '1 ' + w) || hits.find(p => /\bmedium\b/.test(p.text)) ||
              hits.find(p => p.text.startsWith('1 ' + w)) || hits[0];
  return hit ? hit.grams / (parseFloat(hit.text) || 1) : null;
}

export const code = async (inputs) => {
  let missing = inputs.missing;
  if (typeof missing === 'string') { try { missing = JSON.parse(missing); } catch { missing = []; } }
  if (!Array.isArray(missing)) missing = [];
  const key = inputs.fdc_api_key || 'DEMO_KEY';
  const new_foods = [];
  const not_found = [];
  const errors = [];

  const search = async (query, dataType) => {
    const res = await fetch('https://api.nal.usda.gov/fdc/v1/foods/search?api_key=' + encodeURIComponent(key), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ query, pageSize: 5, dataType }),
    });
    if (!res.ok) throw new Error('FoodData Central HTTP ' + res.status);
    const data = await res.json();
    return (data.foods || []).find(f => nutrient(f, ['208', '958', '957'], 'kcal') != null);
  };

  for (const item of missing.slice(0, CAP)) {
    try {
      const branded = !!(item.brand && String(item.brand).trim());
      // FNDDS first: it is the only set with household portions ("1 egg = 50 g").
      const food = branded ? await search(item.brand + ' ' + item.name, ['Branded'])
        : await search(item.usda_query || item.name, ['Survey (FNDDS)']) ||
          await search(item.usda_query || item.name, ['Foundation', 'SR Legacy']);
      if (!food) { not_found.push(item.name); continue; }

      // FoodData Central nutrients are per 100 g (per 100 ml for liquid branded foods).
      const per100 = {
        calories: nutrient(food, ['208', '958', '957'], 'kcal'),
        protein_g: nutrient(food, ['203']) ?? 0,
        carbs_g: nutrient(food, ['205']) ?? 0,
        fat_g: nutrient(food, ['204']) ?? 0,
      };
      const baseUnit = /^(ml|mlt)$/i.test(String(food.servingSizeUnit || '')) ? 'ml' : 'g';
      let serving_size = 100, serving_unit = baseUnit, scale = 1;

      const unit = canon(item.unit);
      const volume = VOLUME[unit];
      if (unit && !MASS.has(unit) && !(volume && baseUnit === 'ml')) {
        const portions = (food.foodMeasures || [])
          .filter(m => m.gramWeight > 0)
          .map(m => ({ text: String(m.disseminationText || '').toLowerCase().replace(/tablespoon/g, 'tbsp').replace(/teaspoon/g, 'tsp'),
                       grams: Number(m.gramWeight) }));
        const household = branded && food.servingSize > 0 ? Number(food.servingSize) : null;
        if (household && food.householdServingFullText) {
          portions.push({ text: String(food.householdServingFullText).toLowerCase(), grams: household });
        }
        const typical = household || (portions.find(p => p.text === 'quantity not specified') || {}).grams;
        // For volumes any volume portion will do: the database converts between cups, tbsp, ml...
        for (const word of volume ? [volume, 'cup', 'tbsp', 'tsp', 'fl oz'] : [unit]) {
          const grams = portionGrams(portions, word) ||
            (['serving', 'piece', 'item', 'whole', 'each'].includes(word) ? typical : null);
          if (grams) { serving_size = 1; serving_unit = word; scale = grams / 100; break; }
        }
      }

      new_foods.push({
        name: String(item.name).toLowerCase().trim(),
        brand: String(item.brand || '').toLowerCase().trim(),
        description: food.description,
        serving_size, serving_unit,
        calories: r2(per100.calories * scale),
        protein_g: r2(per100.protein_g * scale),
        carbs_g: r2(per100.carbs_g * scale),
        fat_g: r2(per100.fat_g * scale),
        source_url: 'https://fdc.nal.usda.gov/food-details/' + food.fdcId + '/nutrients',
      });
    } catch (e) {
      errors.push(item.name + ': ' + (e && e.message ? e.message : String(e)));
      not_found.push(item.name);
    }
  }

  return {
    new_foods,
    lookup: { over_cap: Math.max(0, missing.length - CAP), not_found, errors },
  };
};
